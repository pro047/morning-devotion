//
//  ExpiryRemindersTests.swift
//  MorningDevotionTests
//

#if DEBUG
import Foundation
import Testing
@testable import MorningDevotion

/// Fake notification center: records calls in order. Optionally throws on schedule for given ids.
private actor FakeCenter: ReminderCenter {
    private let failScheduleIDs: Set<String>
    private(set) var log: [String] = []
    private(set) var scheduled: [ExpiryReminder] = []

    init(failScheduleIDs: Set<String> = []) { self.failScheduleIDs = failScheduleIDs }

    func removePending(ids: [String]) async {
        log.append("remove:" + ids.joined(separator: ","))
    }

    func schedule(_ reminder: ExpiryReminder) async throws {
        log.append("schedule:" + reminder.id)
        if failScheduleIDs.contains(reminder.id) { throw URLError(.unknown) }
        scheduled.append(reminder)
    }

    func postNow(id: String, title: String, body: String) async throws {
        log.append("post:" + id)
    }
}

@MainActor
struct ExpiryRemindersTests {

    // MARK: - Helpers

    private static func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private static let seoul = calendar("Asia/Seoul")
    private static let utc = calendar("UTC")

    private static func date(_ cal: Calendar, _ y: Int, _ m: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi, second: s))!
    }

    /// 2026-12-07T01:34:19Z (= Seoul 2026-12-07 10:34:19).
    private static let exp = date(utc, 2026, 12, 7, 1, 34, 19)

    private static let removeAll = "remove:resign.expiry.d2,resign.expiry.d1"

    // MARK: - AC-12 plan

    // AC-12: two reminders, d2 then d1, at 09:00 Seoul two and one days before
    @Test func ac12_planTwoReminders() {
        let now = Self.date(Self.seoul, 2026, 11, 30, 9, 0)
        let plan = ExpiryReminderPlanner.plan(expiration: Self.exp, now: now, calendar: Self.seoul)
        let body = "서명이 2026-12-07 10:34 에 만료됩니다. 앱을 열어 갱신하세요"
        #expect(plan == [
            ExpiryReminder(id: "resign.expiry.d2", fireDate: Self.date(Self.seoul, 2026, 12, 5, 9, 0, 0),
                           title: "서명 만료 예정", body: body),
            ExpiryReminder(id: "resign.expiry.d1", fireDate: Self.date(Self.seoul, 2026, 12, 6, 9, 0, 0),
                           title: "서명 만료 예정", body: body),
        ])
    }

    // AC-12: ids constants
    @Test func ac12_ids() {
        #expect(ExpiryReminderPlanner.twoDaysID == "resign.expiry.d2")
        #expect(ExpiryReminderPlanner.oneDayID == "resign.expiry.d1")
        #expect(ExpiryReminderPlanner.allIDs == ["resign.expiry.d2", "resign.expiry.d1"])
    }

    // AC-12 boundary: fire time and body follow calendar.timeZone (UTC calendar → 09:00Z, body in UTC)
    @Test func ac12_planFollowsCalendarTimeZone() {
        let now = Self.date(Self.utc, 2026, 11, 30, 0, 0)
        let plan = ExpiryReminderPlanner.plan(expiration: Self.exp, now: now, calendar: Self.utc)
        #expect(plan.map(\.fireDate) == [Self.date(Self.utc, 2026, 12, 5, 9, 0), Self.date(Self.utc, 2026, 12, 6, 9, 0)])
        #expect(plan.first?.body == "서명이 2026-12-07 01:34 에 만료됩니다. 앱을 열어 갱신하세요")
    }

    // MARK: - AC-13 plan boundaries

    // AC-13: now exactly at d2 fire time → only d1 (same instant counts as past)
    @Test func ac13_exactFireTimeIsPast() {
        let now = Self.date(Self.seoul, 2026, 12, 5, 9, 0, 0)
        let plan = ExpiryReminderPlanner.plan(expiration: Self.exp, now: now, calendar: Self.seoul)
        #expect(plan.map(\.id) == ["resign.expiry.d1"])
        #expect(plan.first?.fireDate == Self.date(Self.seoul, 2026, 12, 6, 9, 0, 0))
    }

    // AC-13 boundary: one second before d2 fire time → both
    @Test func ac13_justBeforeFireTimeKeepsBoth() {
        let now = Self.date(Self.seoul, 2026, 12, 5, 8, 59, 59)
        #expect(ExpiryReminderPlanner.plan(expiration: Self.exp, now: now, calendar: Self.seoul).map(\.id)
                == ["resign.expiry.d2", "resign.expiry.d1"])
    }

    // AC-13: after both fire times → []
    @Test func ac13_afterBothIsEmpty() {
        let now = Self.date(Self.seoul, 2026, 12, 6, 10, 0)
        #expect(ExpiryReminderPlanner.plan(expiration: Self.exp, now: now, calendar: Self.seoul).isEmpty)
    }

    // AC-13: nil expiration → []
    @Test func ac13_nilExpirationIsEmpty() {
        let now = Self.date(Self.seoul, 2026, 11, 30, 9, 0)
        #expect(ExpiryReminderPlanner.plan(expiration: nil, now: now, calendar: Self.seoul).isEmpty)
    }

    // MARK: - AC-14 reschedule

    // AC-14: remove all ids first, then schedule d2, d1
    @Test func ac14_rescheduleOrder() async {
        let center = FakeCenter()
        let now = Self.date(Self.seoul, 2026, 11, 30, 9, 0)
        await ExpiryReminderScheduler.reschedule(expiration: Self.exp, now: now, calendar: Self.seoul, center: center)
        #expect(await center.log == [Self.removeAll, "schedule:resign.expiry.d2", "schedule:resign.expiry.d1"])
        #expect(await center.scheduled == ExpiryReminderPlanner.plan(expiration: Self.exp, now: now, calendar: Self.seoul))
    }

    // AC-14: nil expiration → remove only
    @Test func ac14_nilExpirationRemovesOnly() async {
        let center = FakeCenter()
        let now = Self.date(Self.seoul, 2026, 11, 30, 9, 0)
        await ExpiryReminderScheduler.reschedule(expiration: nil, now: now, calendar: Self.seoul, center: center)
        #expect(await center.log == [Self.removeAll])
    }

    // AC-14 boundary: all fire times past → remove only (stale reminders still cleared)
    @Test func ac14_pastPlanRemovesOnly() async {
        let center = FakeCenter()
        let now = Self.date(Self.seoul, 2026, 12, 6, 10, 0)
        await ExpiryReminderScheduler.reschedule(expiration: Self.exp, now: now, calendar: Self.seoul, center: center)
        #expect(await center.log == [Self.removeAll])
    }

    // AC-14: d2 schedule throws → d1 still scheduled
    @Test func ac14_scheduleErrorDoesNotStopNext() async {
        let center = FakeCenter(failScheduleIDs: ["resign.expiry.d2"])
        let now = Self.date(Self.seoul, 2026, 11, 30, 9, 0)
        await ExpiryReminderScheduler.reschedule(expiration: Self.exp, now: now, calendar: Self.seoul, center: center)
        #expect(await center.log == [Self.removeAll, "schedule:resign.expiry.d2", "schedule:resign.expiry.d1"])
        #expect(await center.scheduled.map(\.id) == ["resign.expiry.d1"])
    }
}
#endif
