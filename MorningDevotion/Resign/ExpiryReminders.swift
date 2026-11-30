//
//  ExpiryReminders.swift
//  MorningDevotion
//

#if DEBUG
import Foundation
import UserNotifications

nonisolated struct ExpiryReminder: Equatable, Sendable {
    let id: String
    let fireDate: Date
    let title: String
    let body: String
}

nonisolated enum ExpiryReminderPlanner {
    static let twoDaysID = "resign.expiry.d2"
    static let oneDayID = "resign.expiry.d1"
    static var allIDs: [String] { [twoDaysID, oneDayID] }

    static func plan(expiration: Date?, now: Date, calendar: Calendar) -> [ExpiryReminder] {
        guard let expiration else { return [] }
        let expiryDay = calendar.startOfDay(for: expiration)
        let body = "서명이 \(ProvisionExpiry.formatDateTime(expiration, calendar: calendar)) 에 만료됩니다. 앱을 열어 갱신하세요"
        let entries: [(id: String, back: Int)] = [(twoDaysID, 2), (oneDayID, 1)]
        return entries.compactMap { entry in
            guard let day = calendar.date(byAdding: .day, value: -entry.back, to: expiryDay),
                  let fire = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day),
                  fire > now else { return nil }
            return ExpiryReminder(id: entry.id, fireDate: fire, title: "서명 만료 예정", body: body)
        }
    }
}

/// Notification boundary. Tests inject a fake.
nonisolated protocol ReminderCenter: Sendable {
    func removePending(ids: [String]) async
    func schedule(_ reminder: ExpiryReminder) async throws
    func postNow(id: String, title: String, body: String) async throws
}

nonisolated struct UserNotificationReminderCenter: ReminderCenter {
    func removePending(ids: [String]) async {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    func schedule(_ reminder: ExpiryReminder) async throws {
        let content = UNMutableNotificationContent()
        content.title = reminder.title
        content.body = reminder.body
        content.sound = .default
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: reminder.fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        try await UNUserNotificationCenter.current()
            .add(UNNotificationRequest(identifier: reminder.id, content: content, trigger: trigger))
    }

    func postNow(id: String, title: String, body: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        try await UNUserNotificationCenter.current()
            .add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
}

nonisolated enum ExpiryReminderScheduler {
    static func reschedule(expiration: Date?, now: Date, calendar: Calendar,
                           center: some ReminderCenter) async {
        await center.removePending(ids: ExpiryReminderPlanner.allIDs)
        for reminder in ExpiryReminderPlanner.plan(expiration: expiration, now: now, calendar: calendar) {
            try? await center.schedule(reminder)
        }
    }
}
#endif
