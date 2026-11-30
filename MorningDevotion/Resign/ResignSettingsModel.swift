//
//  ResignSettingsModel.swift
//  MorningDevotion
//

#if DEBUG
import Foundation
import Observation

@Observable @MainActor
final class ResignSettingsModel {
    private let expiration: Date?
    private let client: ResignClient
    private let calendar: Calendar
    private let now: () -> Date
    private let pollInterval: TimeInterval
    private let pollTimeout: TimeInterval
    private let sleep: (TimeInterval) async -> Void

    static let resignButtonTitle = "갱신"

    /// App version for the settings screen (CFBundleShortVersionString only, no build number).
    nonisolated static func versionText(_ info: [String: Any]?) -> String {
        guard let version = info?["CFBundleShortVersionString"] as? String, !version.isEmpty else { return "알 수 없음" }
        return version
    }
    static let defaultPollInterval: TimeInterval = 2
    static let defaultPollTimeout: TimeInterval = 120

    enum PollStep: Equatable {
        case keepPolling(sawRunning: Bool)
        case finishedOK(ResignStatus)
        case finishedFailed(ResignStatus)
        case finishedUnreachable
    }

    private(set) var statusText: String?
    private(set) var resignMessage: String?
    private(set) var isSending = false

    init(expiration: Date?,
         client: ResignClient,
         calendar: Calendar,
         now: @escaping () -> Date,
         pollInterval: TimeInterval = ResignSettingsModel.defaultPollInterval,
         pollTimeout: TimeInterval = ResignSettingsModel.defaultPollTimeout,
         sleep: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.expiration = expiration
        self.client = client
        self.calendar = calendar
        self.now = now
        self.pollInterval = pollInterval
        self.pollTimeout = pollTimeout
        self.sleep = sleep
    }

    static func step(for result: ResignStatusOutcome, sawRunning: Bool) -> PollStep {
        switch result {
        case .unreachable, .unauthorized, .notConfigured:
            return .finishedUnreachable
        case .loaded(let status):
            switch status.state {
            case "running": return .keepPolling(sawRunning: true)
            case "ok": return sawRunning ? .finishedOK(status) : .keepPolling(sawRunning: false)
            case "failed": return sawRunning ? .finishedFailed(status) : .keepPolling(sawRunning: false)
            default: return .keepPolling(sawRunning: sawRunning)
            }
        }
    }

    static func failureMessage(_ status: ResignStatus) -> String {
        guard let message = status.message, !message.isEmpty else { return "갱신 실패" }
        return "갱신 실패: \(message)"
    }

    var expiryText: String {
        ProvisionExpiry.label(expiration: expiration, now: now(), calendar: calendar)
    }

    func loadStatus() async {
        statusText = ResignStatusText.text(for: await client.fetchStatus(), calendar: calendar)
    }

    func resign() async {
        guard !isSending else { return }
        isSending = true
        defer { isSending = false }
        resignMessage = nil

        let outcome = await client.startResign()
        guard outcome == .started else {
            resignMessage = outcome.message
            return
        }

        let deadline = now().addingTimeInterval(pollTimeout)
        var sawRunning = false
        while true {
            let remaining = deadline.timeIntervalSince(now())
            if remaining <= 0 { break }
            await sleep(min(pollInterval, remaining))
            if Task.isCancelled { return }
            if now() >= deadline { break }
            let result = await client.fetchStatus()
            if Task.isCancelled { return }
            switch Self.step(for: result, sawRunning: sawRunning) {
            case .finishedUnreachable:
                resignMessage = ResignStartOutcome.unreachable.message
                return
            case .finishedFailed(let status):
                resignMessage = Self.failureMessage(status)
                return
            case .finishedOK(let status):
                statusText = ResignStatusText.describe(status, calendar: calendar)
                resignMessage = nil
                return
            case .keepPolling(let saw):
                sawRunning = saw
            }
        }
        resignMessage = ResignStartOutcome.unreachable.message
    }
}
#endif
