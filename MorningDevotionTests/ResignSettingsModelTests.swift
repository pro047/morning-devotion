//
//  ResignSettingsModelTests.swift
//  MorningDevotionTests
//

#if DEBUG
import Foundation
import Testing
@testable import MorningDevotion

/// Fake Mac server: fixed reply, request count recorded. No network.
private actor FakeMac: ResignHTTPTransport {
    enum Reply: Sendable {
        case response(Int, Data)
        case failure(URLError)
    }

    private let reply: Reply
    private(set) var requests: [URLRequest] = []

    init(_ reply: Reply) { self.reply = reply }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        requests.append(request)
        switch reply {
        case .response(let code, let body): return (body, code)
        case .failure(let error): throw error
        }
    }
}

/// Fake Mac server that holds the first request until `release()`. Later requests return 202 at once.
private actor GatedMac: ResignHTTPTransport {
    private var gate: CheckedContinuation<Void, Never>?
    private var arrivalWaiter: CheckedContinuation<Void, Never>?
    private var arrived = false
    private(set) var count = 0

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        count += 1
        if count > 1 { return (Data(), 202) }
        arrived = true
        arrivalWaiter?.resume()
        arrivalWaiter = nil
        await withCheckedContinuation { gate = $0 }
        return (Data(#"{"state":"running"}"#.utf8), 202)
    }

    func waitUntilArrived() async {
        if arrived { return }
        await withCheckedContinuation { arrivalWaiter = $0 }
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}

@MainActor
struct ResignSettingsModelTests {

    // MARK: - Helpers

    private static let config = ResignConfig(host: "192.168.0.10", token: "abc")

    private static func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private static let seoul = calendar("Asia/Seoul")

    /// 2026-12-07T01:34:19Z (= Seoul 2026-12-07 10:34:19).
    private static let exp = calendar("UTC").date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 1, minute: 34, second: 19))!
    /// Seoul 2026-11-30 09:00.
    private static let now = seoul.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 9, minute: 0))!

    private static let failedJSON =
        #"{"state":"failed","message":"codesign 실패","installed_expiry":"2026-12-07T01:34:19Z","updated_at":"2026-11-30T01:34:28Z"}"#

    private static func model(expiration: Date? = ResignSettingsModelTests.exp,
                              config: ResignConfig? = ResignSettingsModelTests.config,
                              transport: some ResignHTTPTransport) -> ResignSettingsModel {
        let fixedNow = Self.now
        return ResignSettingsModel(expiration: expiration,
                                   client: ResignClient(config: config, transport: transport),
                                   calendar: Self.seoul, now: { fixedNow })
    }

    // MARK: - AC-18 loadStatus / expiryText

    // AC-18: statusText nil before load, failed status text after
    @Test func ac18_loadFailedStatus() async {
        let model = Self.model(transport: FakeMac(.response(200, Data(Self.failedJSON.utf8))))
        #expect(model.statusText == nil)
        await model.loadStatus()
        #expect(model.statusText == "실패 · codesign 실패 · 2026-11-30 10:34")
    }

    // AC-18: 401 → token message
    @Test func ac18_loadUnauthorized() async {
        let model = Self.model(transport: FakeMac(.response(401, Data())))
        await model.loadStatus()
        #expect(model.statusText == "토큰이 맞지 않습니다")
    }

    // AC-18 boundary: transport throws → unreachable message
    @Test func ac18_loadUnreachable() async {
        let model = Self.model(transport: FakeMac(.failure(URLError(.timedOut))))
        await model.loadStatus()
        #expect(model.statusText == "맥에 연결할 수 없습니다 (같은 Wi-Fi, 맥 켜짐 확인)")
    }

    // AC-18: config nil → not-configured message, no request
    @Test func ac18_loadNotConfigured() async {
        let fake = FakeMac(.response(200, Data(Self.failedJSON.utf8)))
        let model = Self.model(config: nil, transport: fake)
        await model.loadStatus()
        #expect(model.statusText == "맥 설정이 없습니다")
        #expect(await fake.requests.isEmpty)
    }

    // AC-18: expiryText for nil and known expiration
    @Test func ac18_expiryText() {
        let fake = FakeMac(.response(200, Data()))
        #expect(Self.model(expiration: nil, transport: fake).expiryText == "만료일을 알 수 없음")
        #expect(Self.model(transport: fake).expiryText == "2026-12-07 10:34 (D-7)")
    }

    // AC-18 boundary: expiryText reads now() each time (not frozen at init)
    @Test func ac18_expiryTextUsesCurrentNow() {
        var current = Self.now
        let model = ResignSettingsModel(expiration: Self.exp,
                                        client: ResignClient(config: Self.config, transport: FakeMac(.response(200, Data()))),
                                        calendar: Self.seoul, now: { current })
        #expect(model.expiryText == "2026-12-07 10:34 (D-7)")
        current = Self.seoul.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 11, minute: 0))!
        #expect(model.expiryText == "2026-12-07 10:34 (만료됨)")
    }

    // MARK: - AC-19 resign

    // AC-19: 202 → started message, isSending false afterwards, one POST
    @Test func ac19_resignStarted() async {
        let fake = FakeMac(.response(202, Data(#"{"state":"running"}"#.utf8)))
        let model = Self.model(transport: fake)
        #expect(model.resignMessage == nil)
        #expect(model.isSending == false)
        await model.resign()
        #expect(model.resignMessage == "갱신을 시작했습니다. 잠시 뒤 앱이 다시 시작됩니다")
        #expect(model.isSending == false)
        let requests = await fake.requests
        #expect(requests.count == 1)
        #expect(requests.first?.httpMethod == "POST")
        #expect(requests.first?.url?.absoluteString == "http://192.168.0.10:8787/resign")
    }

    // AC-19: transport throws → unreachable message
    @Test func ac19_resignUnreachable() async {
        let model = Self.model(transport: FakeMac(.failure(URLError(.cannotConnectToHost))))
        await model.resign()
        #expect(model.resignMessage == "맥에 연결할 수 없습니다 (같은 Wi-Fi, 맥 켜짐 확인)")
        #expect(model.isSending == false)
    }

    // AC-19: config nil → not-configured message, no request
    @Test func ac19_resignNotConfigured() async {
        let fake = FakeMac(.response(202, Data()))
        let model = Self.model(config: nil, transport: fake)
        await model.resign()
        #expect(model.resignMessage == "맥 설정이 없습니다")
        #expect(await fake.requests.isEmpty)
        #expect(model.isSending == false)
    }

    // AC-19 boundary: 409 → already-running message
    @Test func ac19_resignAlreadyRunning() async {
        let model = Self.model(transport: FakeMac(.response(409, Data(#"{"error":"already running","state":"running"}"#.utf8))))
        await model.resign()
        #expect(model.resignMessage == "이미 갱신 중입니다")
    }

    // AC-19 boundary: isSending true while in flight; a second resign() during flight sends nothing
    @Test(.timeLimit(.minutes(1))) func ac19_resignWhileSendingIsIgnored() async {
        let gated = GatedMac()
        let model = Self.model(transport: gated)
        let first = Task { await model.resign() }
        await gated.waitUntilArrived()
        #expect(model.isSending == true)
        #expect(model.resignMessage == nil)

        await model.resign()
        #expect(await gated.count == 1)
        #expect(model.isSending == true)

        await gated.release()
        await first.value
        #expect(model.isSending == false)
        #expect(model.resignMessage == "갱신을 시작했습니다. 잠시 뒤 앱이 다시 시작됩니다")
        #expect(await gated.count == 1)
    }
}
#endif
