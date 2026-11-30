//
//  ResignAPI.swift
//  MorningDevotion
//

#if DEBUG
import Foundation

nonisolated struct ResignConfig: Equatable, Sendable {
    let host: String
    let token: String
    static let hostInfoKey = "ResignMacHost"
    static let tokenInfoKey = "ResignToken"

    static func read(from info: [String: Any]?) -> ResignConfig? {
        guard let host = info?[hostInfoKey] as? String, !host.isEmpty,
              let token = info?[tokenInfoKey] as? String, !token.isEmpty else { return nil }
        return ResignConfig(host: host, token: token)
    }
}

/// Network boundary. Returns body and HTTP status code. Throws on connection failure / timeout.
nonisolated protocol ResignHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

nonisolated struct URLSessionResignTransport: ResignHTTPTransport {
    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http.statusCode)
    }
}

nonisolated enum ResignStartOutcome: Equatable, Sendable {
    case started, alreadyRunning, unauthorized, unreachable, notConfigured
    case unexpected(Int)

    var message: String {
        switch self {
        case .started: "갱신을 시작했습니다. 잠시 뒤 앱이 다시 시작됩니다"
        case .alreadyRunning: "이미 갱신 중입니다"
        case .unauthorized: "토큰이 맞지 않습니다"
        case .unreachable: "맥에 연결할 수 없습니다 (같은 Wi-Fi, 맥 켜짐 확인)"
        case .notConfigured: "맥 설정이 없습니다"
        case .unexpected(let code): "맥 응답 오류 (HTTP \(code))"
        }
    }
}

nonisolated struct ResignStatus: Equatable, Sendable {
    let state: String
    let message: String?
    let installedExpiry: String?
    let updatedAt: String?
}

nonisolated enum ResignStatusOutcome: Equatable, Sendable {
    case loaded(ResignStatus)
    case unauthorized
    case unreachable
    case notConfigured
}

nonisolated enum ResignAPI {
    static let port = 8787
    static let timeout: TimeInterval = 10

    static func resignRequest(_ config: ResignConfig) -> URLRequest? {
        request(config, path: "resign", method: "POST")
    }

    static func statusRequest(_ config: ResignConfig) -> URLRequest? {
        request(config, path: "status", method: "GET")
    }

    private static func request(_ config: ResignConfig, path: String, method: String) -> URLRequest? {
        // Reject hosts URL(string:) would silently percent-encode (spaces etc.).
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        guard !config.host.isEmpty,
              config.host.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              let url = URL(string: "http://\(config.host):\(port)/\(path)") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        return request
    }

    static func startOutcome(statusCode: Int) -> ResignStartOutcome {
        switch statusCode {
        case 202: .started
        case 409: .alreadyRunning
        case 401: .unauthorized
        default: .unexpected(statusCode)
        }
    }

    static func decodeStatus(_ data: Data) -> ResignStatus? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let state = dictionary["state"] as? String else { return nil }
        return ResignStatus(state: state,
                            message: dictionary["message"] as? String,
                            installedExpiry: dictionary["installed_expiry"] as? String,
                            updatedAt: dictionary["updated_at"] as? String)
    }
}

nonisolated enum ResignStatusText {
    static func describe(_ status: ResignStatus, calendar: Calendar) -> String {
        let label: String
        switch status.state {
        case "ok": label = "성공"
        case "failed": label = "실패"
        case "running": label = "진행 중"
        default: label = "알 수 없음"
        }
        var parts = [label]
        if let message = status.message, !message.isEmpty { parts.append(message) }
        if let updatedAt = status.updatedAt { parts.append(formatUpdatedAt(updatedAt, calendar: calendar)) }
        return parts.joined(separator: " · ")
    }

    static func text(for outcome: ResignStatusOutcome, calendar: Calendar) -> String {
        switch outcome {
        case .loaded(let status): describe(status, calendar: calendar)
        case .unauthorized: ResignStartOutcome.unauthorized.message
        case .unreachable: ResignStartOutcome.unreachable.message
        case .notConfigured: ResignStartOutcome.notConfigured.message
        }
    }

    private static func formatUpdatedAt(_ raw: String, calendar: Calendar) -> String {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = plain.date(from: raw) ?? fractional.date(from: raw) else { return raw }
        return ProvisionExpiry.formatDateTime(date, calendar: calendar)
    }
}

nonisolated struct ResignClient: Sendable {
    private let config: ResignConfig?
    private let transport: any ResignHTTPTransport

    init(config: ResignConfig?, transport: some ResignHTTPTransport) {
        self.config = config
        self.transport = transport
    }

    func startResign() async -> ResignStartOutcome {
        guard let config, let request = ResignAPI.resignRequest(config) else { return .notConfigured }
        do {
            let (_, code) = try await transport.send(request)
            return ResignAPI.startOutcome(statusCode: code)
        } catch {
            return .unreachable
        }
    }

    func fetchStatus() async -> ResignStatusOutcome {
        guard let config, let request = ResignAPI.statusRequest(config) else { return .notConfigured }
        do {
            let (data, code) = try await transport.send(request)
            switch code {
            case 200:
                guard let status = ResignAPI.decodeStatus(data) else { return .unreachable }
                return .loaded(status)
            case 401: return .unauthorized
            default: return .unreachable
            }
        } catch {
            return .unreachable
        }
    }
}
#endif
