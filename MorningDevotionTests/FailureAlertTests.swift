//
//  FailureAlertTests.swift
//  MorningDevotionTests
//

#if DEBUG
import Foundation
import Testing
@testable import MorningDevotion

/// Fake Mac server for /status: fixed reply. No network.
private actor FakeMac: ResignHTTPTransport {
    enum Reply: Sendable {
        case response(Int, Data)
        case failure(URLError)
    }

    private let reply: Reply
    private(set) var requestCount = 0

    init(_ reply: Reply) { self.reply = reply }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        requestCount += 1
        switch reply {
        case .response(let code, let body): return (body, code)
        case .failure(let error): throw error
        }
    }
}

/// Fake notification center: records postNow calls. Optionally throws on postNow.
private actor FakeCenter: ReminderCenter {
    struct Post: Equatable, Sendable {
        let id: String
        let title: String
        let body: String
    }

    private let failPost: Bool
    private(set) var posts: [Post] = []
    private(set) var log: [String] = []

    init(failPost: Bool = false) { self.failPost = failPost }

    func removePending(ids: [String]) async { log.append("remove:" + ids.joined(separator: ",")) }

    func schedule(_ reminder: ExpiryReminder) async throws { log.append("schedule:" + reminder.id) }

    func postNow(id: String, title: String, body: String) async throws {
        log.append("post:" + id)
        if failPost { throw URLError(.unknown) }
        posts.append(Post(id: id, title: title, body: body))
    }
}

@MainActor
struct FailureAlertTests {

    // MARK: - Helpers

    private static let config = ResignConfig(host: "192.168.0.10", token: "abc")
    private static let updatedAt = "2026-11-30T01:34:28Z"

    private static func status(_ state: String, message: String? = "codesign 실패",
                               updatedAt: String? = updatedAt) -> ResignStatus {
        ResignStatus(state: state, message: message, installedExpiry: nil, updatedAt: updatedAt)
    }

    private static let failedJSON =
        #"{"state":"failed","message":"codesign 실패","installed_expiry":"2026-12-07T01:34:19Z","updated_at":"2026-11-30T01:34:28Z"}"#

    /// Isolated UserDefaults suite per test; removed afterwards.
    private static func withSuite(_ body: (_ suiteName: String, _ defaults: UserDefaults) async throws -> Void) async throws {
        let suiteName = "test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try await body(suiteName, defaults)
    }

    private static func client(_ reply: FakeMac.Reply) -> (ResignClient, FakeMac) {
        let fake = FakeMac(reply)
        return (ResignClient(config: config, transport: fake), fake)
    }

    // MARK: - AC-15 alert rule

    // AC-15: constants
    @Test func ac15_constants() {
        #expect(FailureAlertRule.notificationID == "resign.failure")
        #expect(FailureAlertRule.title == "서명 갱신 실패")
    }

    // AC-15: failed + not yet notified → body; same key → nil; different key → body
    @Test func ac15_failedDedup() {
        let s = Self.status("failed")
        #expect(FailureAlertRule.alertBody(for: s, lastNotifiedKey: nil) == "자동 서명 갱신 실패: codesign 실패")
        #expect(FailureAlertRule.alertBody(for: s, lastNotifiedKey: Self.updatedAt) == nil)
        #expect(FailureAlertRule.alertBody(for: s, lastNotifiedKey: "2026-11-29T01:00:00Z") == "자동 서명 갱신 실패: codesign 실패")
    }

    // AC-15: non-failed states → nil
    @Test(arguments: ["ok", "running", "unknown"])
    func ac15_nonFailedIsNil(state: String) {
        #expect(FailureAlertRule.alertBody(for: Self.status(state), lastNotifiedKey: nil) == nil)
    }

    // AC-15 boundary: state compared exactly ("FAILED" is not "failed")
    @Test func ac15_stateIsCaseSensitive() {
        #expect(FailureAlertRule.alertBody(for: Self.status("FAILED"), lastNotifiedKey: nil) == nil)
    }

    // AC-15: failed + message nil → empty message part
    @Test func ac15_nilMessage() {
        #expect(FailureAlertRule.alertBody(for: Self.status("failed", message: nil), lastNotifiedKey: nil) == "자동 서명 갱신 실패: ")
    }

    // AC-15: updatedAt nil → dedup key ""; last "" → nil, last nil → body
    @Test func ac15_nilUpdatedAt() {
        let s = Self.status("failed", updatedAt: nil)
        #expect(FailureAlertRule.dedupKey(s) == "")
        #expect(FailureAlertRule.alertBody(for: s, lastNotifiedKey: "") == nil)
        #expect(FailureAlertRule.alertBody(for: s, lastNotifiedKey: nil) == "자동 서명 갱신 실패: codesign 실패")
    }

    // AC-15: dedup key is updatedAt text as is
    @Test func ac15_dedupKey() {
        #expect(FailureAlertRule.dedupKey(Self.status("failed")) == Self.updatedAt)
    }

    // MARK: - AC-16 store

    // AC-16: nil at first, persisted across store instances on the same suite, under the fixed key
    @Test func ac16_storePersists() async throws {
        try await Self.withSuite { suiteName, defaults in
            #expect(FailureAlertStore.key == "resign.lastNotifiedFailure")
            let store = FailureAlertStore(defaults: defaults)
            #expect(store.lastNotifiedKey == nil)
            store.markNotified("U")
            #expect(store.lastNotifiedKey == "U")
            let reopened = FailureAlertStore(defaults: try #require(UserDefaults(suiteName: suiteName)))
            #expect(reopened.lastNotifiedKey == "U")
            #expect(defaults.string(forKey: "resign.lastNotifiedFailure") == "U")
        }
    }

    // AC-16 boundary: a later mark overwrites the earlier one
    @Test func ac16_markOverwrites() async throws {
        try await Self.withSuite { _, defaults in
            let store = FailureAlertStore(defaults: defaults)
            store.markNotified("U1")
            store.markNotified("U2")
            #expect(FailureAlertStore(defaults: defaults).lastNotifiedKey == "U2")
        }
    }

    // MARK: - AC-17 background refresh run

    // AC-17: failed status → one post, store marked; second run with same store → no new post
    @Test func ac17_postsOnceForSameFailure() async throws {
        try await Self.withSuite { _, defaults in
            let store = FailureAlertStore(defaults: defaults)
            let center = FakeCenter()
            let (client, _) = Self.client(.response(200, Data(Self.failedJSON.utf8)))

            await ResignStatusRefresh.run(client: client, store: store, center: center)
            #expect(await center.posts == [FakeCenter.Post(id: "resign.failure", title: "서명 갱신 실패",
                                                           body: "자동 서명 갱신 실패: codesign 실패")])
            #expect(store.lastNotifiedKey == Self.updatedAt)

            await ResignStatusRefresh.run(client: client, store: store, center: center)
            #expect(await center.posts.count == 1)
            #expect(await center.log == ["post:resign.failure"])
        }
    }

    // AC-17: transport throws → no post, store unchanged
    @Test func ac17_unreachableDoesNothing() async throws {
        try await Self.withSuite { _, defaults in
            let store = FailureAlertStore(defaults: defaults)
            let center = FakeCenter()
            let (client, fake) = Self.client(.failure(URLError(.timedOut)))
            await ResignStatusRefresh.run(client: client, store: store, center: center)
            #expect(await fake.requestCount == 1)
            #expect(await center.log.isEmpty)
            #expect(store.lastNotifiedKey == nil)
        }
    }

    // AC-17 boundary: 401 → no post, store unchanged
    @Test func ac17_unauthorizedDoesNothing() async throws {
        try await Self.withSuite { _, defaults in
            let store = FailureAlertStore(defaults: defaults)
            let center = FakeCenter()
            let (client, _) = Self.client(.response(401, Data(Self.failedJSON.utf8)))
            await ResignStatusRefresh.run(client: client, store: store, center: center)
            #expect(await center.log.isEmpty)
            #expect(store.lastNotifiedKey == nil)
        }
    }

    // AC-17: postNow throws → store stays nil (retried next time)
    @Test func ac17_postFailureLeavesStore() async throws {
        try await Self.withSuite { _, defaults in
            let store = FailureAlertStore(defaults: defaults)
            let center = FakeCenter(failPost: true)
            let (client, _) = Self.client(.response(200, Data(Self.failedJSON.utf8)))
            await ResignStatusRefresh.run(client: client, store: store, center: center)
            #expect(await center.log == ["post:resign.failure"])
            #expect(store.lastNotifiedKey == nil)
        }
    }

    // AC-17: ok status → no post
    @Test func ac17_okDoesNothing() async throws {
        try await Self.withSuite { _, defaults in
            let store = FailureAlertStore(defaults: defaults)
            let center = FakeCenter()
            let (client, _) = Self.client(.response(200, Data(#"{"state":"ok","updated_at":"2026-11-30T01:34:28Z"}"#.utf8)))
            await ResignStatusRefresh.run(client: client, store: store, center: center)
            #expect(await center.log.isEmpty)
            #expect(store.lastNotifiedKey == nil)
        }
    }

    // AC-17 boundary: a new failure (different updated_at) after a notified one → posts again
    @Test func ac17_newFailurePostsAgain() async throws {
        try await Self.withSuite { _, defaults in
            let store = FailureAlertStore(defaults: defaults)
            store.markNotified("2026-11-29T01:00:00Z")
            let center = FakeCenter()
            let (client, _) = Self.client(.response(200, Data(Self.failedJSON.utf8)))
            await ResignStatusRefresh.run(client: client, store: store, center: center)
            #expect(await center.posts.count == 1)
            #expect(store.lastNotifiedKey == Self.updatedAt)
        }
    }

    // AC-17: refresh constants
    @Test func ac17_refreshConstants() {
        #expect(ResignStatusRefresh.taskID == "com.pro047.morningdevotion.resign-status")
        #expect(ResignStatusRefresh.interval == 6 * 60 * 60)
    }
}
#endif
