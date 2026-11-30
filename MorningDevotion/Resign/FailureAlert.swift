//
//  FailureAlert.swift
//  MorningDevotion
//

#if DEBUG
import Foundation

nonisolated enum FailureAlertRule {
    static let notificationID = "resign.failure"
    static let title = "서명 갱신 실패"

    static func dedupKey(_ status: ResignStatus) -> String {
        status.updatedAt ?? ""
    }

    static func alertBody(for status: ResignStatus, lastNotifiedKey: String?) -> String? {
        guard status.state == "failed", dedupKey(status) != lastNotifiedKey else { return nil }
        return "자동 서명 갱신 실패: \(status.message ?? "")"
    }
}

nonisolated final class FailureAlertStore {
    static let key = "resign.lastNotifiedFailure"
    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    var lastNotifiedKey: String? { defaults.string(forKey: Self.key) }

    func markNotified(_ key: String) { defaults.set(key, forKey: Self.key) }
}

nonisolated enum ResignStatusRefresh {
    static let taskID = "com.pro047.morningdevotion.resign-status"
    static let interval: TimeInterval = 6 * 60 * 60

    static func run(client: ResignClient, store: FailureAlertStore, center: some ReminderCenter) async {
        guard case .loaded(let status) = await client.fetchStatus(),
              let body = FailureAlertRule.alertBody(for: status, lastNotifiedKey: store.lastNotifiedKey) else { return }
        do {
            try await center.postNow(id: FailureAlertRule.notificationID,
                                     title: FailureAlertRule.title, body: body)
            store.markNotified(FailureAlertRule.dedupKey(status))
        } catch {
            // Leave the key unset so the next refresh tries again.
        }
    }
}
#endif
