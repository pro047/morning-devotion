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

/// Fake Mac server routed by method: POST gets a fixed reply, GETs get `gets` in order
/// (last one repeats). Optionally holds the N-th GET (1-based) until `release(with:)`.
private actor RoutedMac: ResignHTTPTransport {
    private let post: FakeMac.Reply
    private let gets: [FakeMac.Reply]
    private let holdGET: Int?
    private(set) var requests: [URLRequest] = []
    private var getCount = 0
    private var held: CheckedContinuation<FakeMac.Reply, Never>?
    private var arrivalWaiter: CheckedContinuation<Void, Never>?
    private var arrived = false

    init(post: FakeMac.Reply, gets: [FakeMac.Reply], holdGET: Int? = nil) {
        precondition(!gets.isEmpty)
        self.post = post
        self.gets = gets
        self.holdGET = holdGET
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        requests.append(request)
        let reply: FakeMac.Reply
        if request.httpMethod == "POST" {
            reply = post
        } else {
            getCount += 1
            if getCount == holdGET {
                arrived = true
                arrivalWaiter?.resume()
                arrivalWaiter = nil
                reply = await withCheckedContinuation { held = $0 }
            } else {
                reply = gets[min(getCount - 1, gets.count - 1)]
            }
        }
        switch reply {
        case .response(let code, let body): return (body, code)
        case .failure(let error): throw error
        }
    }

    var postCount: Int { requests.filter { $0.httpMethod == "POST" }.count }
    var getRequestCount: Int { requests.filter { $0.httpMethod == "GET" }.count }

    /// Waits until the held GET has arrived.
    func waitUntilArrived() async {
        if arrived { return }
        await withCheckedContinuation { arrivalWaiter = $0 }
    }

    func release(with reply: FakeMac.Reply) {
        held?.resume(returning: reply)
        held = nil
    }
}

/// Fake clock. Only `advance` / the fake sleeper move it.
@MainActor
private final class PollClock {
    var now: Date
    init(_ now: Date) { self.now = now }
    func advance(_ seconds: TimeInterval) { now += seconds }
}

/// Fake sleep: records the argument, advances the clock, returns at once.
/// If `holdAt` (1-based call index) matches, it waits for `release()` before advancing.
@MainActor
private final class FakeSleeper {
    let clock: PollClock
    private(set) var calls: [TimeInterval] = []
    var holdAt: Int?
    private var gate: CheckedContinuation<Void, Never>?
    private var arrivalWaiter: CheckedContinuation<Void, Never>?
    private var held = false

    init(clock: PollClock, holdAt: Int? = nil) {
        self.clock = clock
        self.holdAt = holdAt
    }

    func sleep(_ seconds: TimeInterval) async {
        calls.append(seconds)
        if calls.count == holdAt {
            held = true
            arrivalWaiter?.resume()
            arrivalWaiter = nil
            await withCheckedContinuation { gate = $0 }
        }
        clock.advance(seconds)
    }

    func waitUntilHeld() async {
        if held { return }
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

    // MARK: - Polling helpers

    private static let unreachableText = "맥에 연결할 수 없습니다 (같은 Wi-Fi, 맥 켜짐 확인)"
    private static let runningJSON = #"{"state":"running","message":"갱신 중"}"#
    private static let okJSON = #"{"state":"ok","message":"","updated_at":"2026-11-30T01:34:28Z"}"#
    private static let unknownJSON = #"{"state":"unknown"}"#

    private static func json(_ text: String) -> FakeMac.Reply { .response(200, Data(text.utf8)) }
    private static var running: FakeMac.Reply { json(runningJSON) }
    private static var ok: FakeMac.Reply { json(okJSON) }
    private static var failed: FakeMac.Reply { json(failedJSON) }
    private static var accepted: FakeMac.Reply { .response(202, Data(#"{"state":"running"}"#.utf8)) }

    private static func status(_ state: String, message: String? = nil) -> ResignStatus {
        ResignStatus(state: state, message: message, installedExpiry: nil, updatedAt: nil)
    }

    /// Model wired to a fake clock and fake sleep. nil interval/timeout → model's own defaults.
    private static func pollingModel(mac: RoutedMac,
                                     clock: PollClock,
                                     sleeper: FakeSleeper,
                                     config: ResignConfig? = ResignConfig(host: "192.168.0.10", token: "abc"),
                                     pollInterval: TimeInterval? = nil,
                                     pollTimeout: TimeInterval? = nil) -> ResignSettingsModel {
        let client = ResignClient(config: config, transport: mac)
        if let pollInterval, let pollTimeout {
            return ResignSettingsModel(expiration: Self.exp, client: client, calendar: Self.seoul,
                                       now: { clock.now },
                                       pollInterval: pollInterval, pollTimeout: pollTimeout,
                                       sleep: { await sleeper.sleep($0) })
        }
        return ResignSettingsModel(expiration: Self.exp, client: client, calendar: Self.seoul,
                                   now: { clock.now },
                                   sleep: { await sleeper.sleep($0) })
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

    // AC-19 (rewritten for F-10b AC-6): 202 → no started message; POST /resign once, then GET /status polling
    @Test(.timeLimit(.minutes(1))) func ac19_resignStarted() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, Self.ok])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        #expect(model.resignMessage == nil)
        #expect(model.isSending == false)
        await model.resign()
        #expect(model.resignMessage == nil)
        #expect(model.resignMessage != "갱신을 시작했습니다. 잠시 뒤 앱이 다시 시작됩니다")
        #expect(model.isSending == false)
        let requests = await mac.requests
        #expect(requests.count == 3)
        #expect(requests.first?.httpMethod == "POST")
        #expect(requests.first?.url?.absoluteString == "http://192.168.0.10:8787/resign")
        #expect(requests.dropFirst().allSatisfy { $0.httpMethod == "GET" && $0.url?.absoluteString == "http://192.168.0.10:8787/status" })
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

    // AC-19 boundary (rewritten as F-10b AC-7): a second resign() during polling sends nothing
    // and does not clear the first call's isSending
    @Test(.timeLimit(.minutes(1))) func ac19_resignWhileSendingIsIgnored() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock, holdAt: 1)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, Self.ok])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        let first = Task { await model.resign() }
        await sleeper.waitUntilHeld()
        #expect(model.isSending == true)
        #expect(model.resignMessage == nil)

        await model.resign()
        #expect(await mac.postCount == 1)
        #expect(model.isSending == true)
        #expect(sleeper.calls.count == 1)

        sleeper.release()
        await first.value
        #expect(model.isSending == false)
        #expect(model.resignMessage == nil)
        #expect(await mac.postCount == 1)
        #expect(await mac.getRequestCount == 2)
    }

    // MARK: - F-10b button title

    // AC-1: button title is "갱신"
    @Test func f10b_ac1_buttonTitle() {
        #expect(ResignSettingsModel.resignButtonTitle == "갱신")
    }

    // MARK: - F-10b polling flow

    // AC-2: 202 → running, running, failed → failure message, statusText untouched (nil)
    @Test(.timeLimit(.minutes(1))) func f10b_ac2_runningThenFailed() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, Self.running, Self.failed])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.resign()
        #expect(model.resignMessage == "갱신 실패: codesign 실패")
        #expect(model.isSending == false)
        #expect(await mac.postCount == 1)
        #expect(await mac.getRequestCount == 3)
        #expect(sleeper.calls == [2, 2, 2])
        #expect(model.statusText == nil)
    }

    // AC-3: always running with default interval/timeout → timeout message, 59 GETs, 60 sleeps
    @Test(.timeLimit(.minutes(1))) func f10b_ac3_timeoutWithDefaults() async {
        #expect(ResignSettingsModel.defaultPollInterval == 2)
        #expect(ResignSettingsModel.defaultPollTimeout == 120)
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.resign()
        #expect(model.resignMessage == Self.unreachableText)
        #expect(model.isSending == false)
        #expect(await mac.getRequestCount == 59)
        #expect(sleeper.calls.count == 60)
        #expect(sleeper.calls.allSatisfy { $0 == 2 })
        #expect(model.statusText == nil)
    }

    // AC-4: injected interval 1 / timeout 5 → 4 GETs, sleeps [1,1,1,1,1]
    @Test(.timeLimit(.minutes(1))) func f10b_ac4_injectedIntervalAndTimeout() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper, pollInterval: 1, pollTimeout: 5)
        await model.resign()
        #expect(await mac.getRequestCount == 4)
        #expect(sleeper.calls == [1, 1, 1, 1, 1])
        #expect(model.resignMessage == Self.unreachableText)
        #expect(model.isSending == false)
    }

    // AC-5: during the first wait after 202 → isSending true, no message; after running → ok → isSending false
    @Test(.timeLimit(.minutes(1))) func f10b_ac5_spinnerStateWhilePolling() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock, holdAt: 1)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, Self.ok])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        let task = Task { await model.resign() }
        await sleeper.waitUntilHeld()
        #expect(model.isSending == true)
        #expect(model.resignMessage == nil)
        #expect(await mac.postCount == 1)
        #expect(await mac.getRequestCount == 0)
        sleeper.release()
        await task.value
        #expect(model.isSending == false)
        #expect(model.resignMessage == nil)
    }

    // AC-6: running → ok → no message, statusText updated to the ok status, 2 GETs
    @Test(.timeLimit(.minutes(1))) func f10b_ac6_runningThenOk() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, Self.ok])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.resign()
        #expect(model.resignMessage == nil)
        #expect(model.isSending == false)
        #expect(await mac.getRequestCount == 2)
        #expect(sleeper.calls == [2, 2])
        #expect(model.statusText == "성공 · 2026-11-30 10:34")
    }

    // AC-7: second resign() while polling returns at once; POST stays 1; first call keeps isSending
    @Test(.timeLimit(.minutes(1))) func f10b_ac7_secondResignWhilePollingIgnored() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock, holdAt: 1)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, Self.failed])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        let first = Task { await model.resign() }
        await sleeper.waitUntilHeld()
        await model.resign()
        #expect(model.isSending == true)
        #expect(await mac.postCount == 1)
        #expect(sleeper.calls == [2])
        sleeper.release()
        await first.value
        #expect(model.isSending == false)
        #expect(model.resignMessage == "갱신 실패: codesign 실패")
        #expect(await mac.postCount == 1)
    }

    // AC-8: non-202 start outcomes never poll (no GET, no sleep), F-10 messages unchanged
    @Test(.timeLimit(.minutes(1))) func f10b_ac8_nonAcceptedDoesNotPoll() async {
        let cases: [(FakeMac.Reply, String)] = [
            (.response(409, Data(#"{"error":"already running","state":"running"}"#.utf8)), "이미 갱신 중입니다"),
            (.response(401, Data()), "토큰이 맞지 않습니다"),
            (.response(500, Data()), "맥 응답 오류 (HTTP 500)"),
            (.failure(URLError(.cannotConnectToHost)), "맥에 연결할 수 없습니다 (같은 Wi-Fi, 맥 켜짐 확인)"),
        ]
        for (post, expected) in cases {
            let clock = PollClock(Self.now)
            let sleeper = FakeSleeper(clock: clock)
            let mac = RoutedMac(post: post, gets: [Self.running])
            let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
            await model.resign()
            #expect(model.resignMessage == expected)
            #expect(model.isSending == false)
            #expect(await mac.postCount == 1)
            #expect(await mac.getRequestCount == 0)
            #expect(sleeper.calls.isEmpty)
        }
    }

    // AC-8: config nil → "맥 설정이 없습니다", zero requests, no sleep
    @Test(.timeLimit(.minutes(1))) func f10b_ac8_notConfiguredDoesNotPoll() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper, config: nil)
        await model.resign()
        #expect(model.resignMessage == "맥 설정이 없습니다")
        #expect(model.isSending == false)
        #expect(await mac.requests.isEmpty)
        #expect(sleeper.calls.isEmpty)
    }

    // AC-9 (a): first GET throws → unreachable at once, 1 GET, sleeps [2]
    @Test(.timeLimit(.minutes(1))) func f10b_ac9a_transportErrorEndsAtOnce() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [.failure(URLError(.timedOut)), Self.running, Self.failed])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.resign()
        #expect(model.resignMessage == Self.unreachableText)
        #expect(model.isSending == false)
        #expect(await mac.getRequestCount == 1)
        #expect(sleeper.calls == [2])
        #expect(model.statusText == nil)
    }

    // AC-9 (b): first GET is 401 → same unreachable text (decision D:221 = yes), 1 GET, sleeps [2]
    @Test(.timeLimit(.minutes(1))) func f10b_ac9b_unauthorizedEndsAtOnce() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [.response(401, Data()), Self.running, Self.failed])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.resign()
        #expect(model.resignMessage == Self.unreachableText)
        #expect(model.isSending == false)
        #expect(await mac.getRequestCount == 1)
        #expect(sleeper.calls == [2])
        #expect(model.statusText == nil)
    }

    // AC-9 (c): running → HTTP 500 → unreachable even after running was seen, 2 GETs
    @Test(.timeLimit(.minutes(1))) func f10b_ac9c_serverErrorAfterRunning() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, .response(500, Data()), Self.failed])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.resign()
        #expect(model.resignMessage == Self.unreachableText)
        #expect(model.isSending == false)
        #expect(await mac.getRequestCount == 2)
        #expect(model.statusText == nil)
    }

    // AC-9 (d): unknown → running → failed → unknown is not a connection failure, 3 GETs
    @Test(.timeLimit(.minutes(1))) func f10b_ac9d_unknownKeepsPolling() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.json(Self.unknownJSON), Self.running, Self.failed])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.resign()
        #expect(model.resignMessage == "갱신 실패: codesign 실패")
        #expect(model.isSending == false)
        #expect(await mac.getRequestCount == 3)
        #expect(model.statusText == nil)
    }

    // AC-9 boundary: 200 with undecodable body during polling → unreachable at once
    @Test(.timeLimit(.minutes(1))) func f10b_ac9_undecodableBodyEndsAtOnce() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, Self.json("not json"), Self.failed])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.resign()
        #expect(model.resignMessage == Self.unreachableText)
        #expect(model.isSending == false)
        #expect(await mac.getRequestCount == 2)
        #expect(sleeper.calls == [2, 2])
    }

    // AC-10: failed without message → "갱신 실패" (no colon); failureMessage for nil / "" / non-empty
    @Test(.timeLimit(.minutes(1))) func f10b_ac10_failedWithoutMessage() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, Self.json(#"{"state":"failed"}"#)])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.resign()
        #expect(model.resignMessage == "갱신 실패")
        #expect(model.isSending == false)
        #expect(await mac.getRequestCount == 2)
        #expect(model.statusText == nil)

        #expect(ResignSettingsModel.failureMessage(Self.status("failed", message: "")) == "갱신 실패")
        #expect(ResignSettingsModel.failureMessage(Self.status("failed", message: nil)) == "갱신 실패")
        #expect(ResignSettingsModel.failureMessage(Self.status("failed", message: "codesign 실패")) == "갱신 실패: codesign 실패")
    }

    // AC-11: a previous failure message is cleared as soon as a new resign() gets 202
    @Test(.timeLimit(.minutes(1))) func f10b_ac11_previousMessageClearedOnNewResign() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, Self.failed, Self.running, Self.ok])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.resign()
        #expect(model.resignMessage == "갱신 실패: codesign 실패")

        sleeper.holdAt = sleeper.calls.count + 1
        let second = Task { await model.resign() }
        await sleeper.waitUntilHeld()
        #expect(model.resignMessage == nil)
        #expect(model.isSending == true)
        #expect(await mac.postCount == 2)
        sleeper.release()
        await second.value
        #expect(model.resignMessage == nil)
        #expect(model.isSending == false)
        #expect(model.statusText == "성공 · 2026-11-30 10:34")
    }

    // AC-12: loadStatus() sends exactly one GET /status, no polling
    @Test(.timeLimit(.minutes(1))) func f10b_ac12_loadStatusSingleGet() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.loadStatus()
        let requests = await mac.requests
        #expect(requests.count == 1)
        #expect(requests.first?.httpMethod == "GET")
        #expect(requests.first?.url?.absoluteString == "http://192.168.0.10:8787/status")
        #expect(sleeper.calls.isEmpty)
        #expect(model.statusText == "진행 중 · 갱신 중")
    }

    // AC-13: an ok seen before running is a previous run's result → ignored; statusText untouched
    @Test(.timeLimit(.minutes(1))) func f10b_ac13_resultBeforeRunningIgnored() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock, holdAt: 2)
        let before = #"{"state":"ok","message":"이전","updated_at":"2026-11-29T00:00:00Z"}"#
        let mac = RoutedMac(post: Self.accepted, gets: [Self.json(before), Self.ok, Self.running, Self.failed])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        await model.loadStatus()
        let beforeText = "성공 · 이전 · 2026-11-29 09:00"
        #expect(model.statusText == beforeText)

        let task = Task { await model.resign() }
        await sleeper.waitUntilHeld()
        // First poll returned the stale ok; still polling, nothing shown yet.
        #expect(await mac.getRequestCount == 2)
        #expect(model.statusText == beforeText)
        #expect(model.resignMessage == nil)
        #expect(model.isSending == true)
        sleeper.release()
        await task.value
        #expect(model.resignMessage == "갱신 실패: codesign 실패")
        #expect(model.statusText == beforeText)
        #expect(await mac.getRequestCount == 4) // 1 loadStatus + 3 polls
        #expect(model.isSending == false)
    }

    // AC-13: pure decision table for step(for:sawRunning:)
    @Test func f10b_ac13_stepDecisionTable() {
        typealias M = ResignSettingsModel
        let running = Self.status("running")
        let ok = Self.status("ok")
        let failed = Self.status("failed", message: "codesign 실패")
        let unknown = Self.status("unknown")
        #expect(M.step(for: .loaded(running), sawRunning: false) == .keepPolling(sawRunning: true))
        #expect(M.step(for: .loaded(ok), sawRunning: false) == .keepPolling(sawRunning: false))
        #expect(M.step(for: .loaded(ok), sawRunning: true) == .finishedOK(ok))
        #expect(M.step(for: .loaded(failed), sawRunning: false) == .keepPolling(sawRunning: false))
        #expect(M.step(for: .loaded(failed), sawRunning: true) == .finishedFailed(failed))
        #expect(M.step(for: .loaded(unknown), sawRunning: true) == .keepPolling(sawRunning: true))
        #expect(M.step(for: .unreachable, sawRunning: false) == .finishedUnreachable)
        #expect(M.step(for: .unreachable, sawRunning: true) == .finishedUnreachable)
        #expect(M.step(for: .unauthorized, sawRunning: false) == .finishedUnreachable)
        #expect(M.step(for: .notConfigured, sawRunning: true) == .finishedUnreachable)
        // Boundaries beyond the design table, following the same rules.
        #expect(M.step(for: .loaded(unknown), sawRunning: false) == .keepPolling(sawRunning: false))
        #expect(M.step(for: .loaded(running), sawRunning: true) == .keepPolling(sawRunning: true))
        #expect(M.step(for: .unauthorized, sawRunning: true) == .finishedUnreachable)
        #expect(M.step(for: .notConfigured, sawRunning: false) == .finishedUnreachable)
    }

    // AC-14: running never seen (always ok) → timeout text, 4 GETs, statusText untouched
    @Test(.timeLimit(.minutes(1))) func f10b_ac14_neverSawRunningTimesOut() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.ok])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper, pollInterval: 1, pollTimeout: 5)
        await model.resign()
        #expect(model.resignMessage == Self.unreachableText)
        #expect(await mac.getRequestCount == 4)
        #expect(sleeper.calls == [1, 1, 1, 1, 1])
        #expect(model.statusText == nil)
        #expect(model.isSending == false)
    }

    // AC-15: the last wait is cut to the remaining time → sleeps [2, 2, 1], 2 GETs
    @Test(.timeLimit(.minutes(1))) func f10b_ac15_lastWaitCutToRemaining() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper, pollInterval: 2, pollTimeout: 5)
        await model.resign()
        #expect(sleeper.calls == [2, 2, 1])
        #expect(await mac.getRequestCount == 2)
        #expect(model.resignMessage == Self.unreachableText)
        #expect(model.isSending == false)
    }

    // AC-15 boundary: interval longer than timeout → one wait of the timeout, no GET
    @Test(.timeLimit(.minutes(1))) func f10b_ac15_intervalLongerThanTimeout() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper, pollInterval: 5, pollTimeout: 3)
        await model.resign()
        #expect(sleeper.calls == [3])
        #expect(await mac.getRequestCount == 0)
        #expect(model.resignMessage == Self.unreachableText)
        #expect(model.isSending == false)
    }

    /// AC-16 driver: GET #1 running, GET #2 held; clock pushed 200 s past start, then GET #2 released with `reply`.
    private static func runPastDeadline(releasing reply: FakeMac.Reply)
        async -> (model: ResignSettingsModel, mac: RoutedMac, sleeper: FakeSleeper) {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running], holdGET: 2)
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        let task = Task { await model.resign() }
        await mac.waitUntilArrived()
        clock.advance(200)
        await mac.release(with: reply)
        await task.value
        return (model, mac, sleeper)
    }

    // AC-16 (a): GET returned after the deadline with running → timeout, no new wait / GET
    @Test(.timeLimit(.minutes(1))) func f10b_ac16a_lateRunningTimesOut() async {
        let (model, mac, sleeper) = await Self.runPastDeadline(releasing: Self.running)
        #expect(model.resignMessage == Self.unreachableText)
        #expect(sleeper.calls == [2, 2])
        #expect(await mac.getRequestCount == 2)
        #expect(model.isSending == false)
    }

    // AC-16 (b): GET returned after the deadline with failed → failure message wins
    @Test(.timeLimit(.minutes(1))) func f10b_ac16b_lateFailedFinishes() async {
        let (model, mac, sleeper) = await Self.runPastDeadline(releasing: Self.failed)
        #expect(model.resignMessage == "갱신 실패: codesign 실패")
        #expect(sleeper.calls == [2, 2])
        #expect(await mac.getRequestCount == 2)
        #expect(model.isSending == false)
        #expect(model.statusText == nil)
    }

    // AC-16 (c): GET returned after the deadline with HTTP 500 → unreachable
    @Test(.timeLimit(.minutes(1))) func f10b_ac16c_lateServerErrorFinishes() async {
        let (model, mac, sleeper) = await Self.runPastDeadline(releasing: .response(500, Data()))
        #expect(model.resignMessage == Self.unreachableText)
        #expect(sleeper.calls == [2, 2])
        #expect(await mac.getRequestCount == 2)
        #expect(model.isSending == false)
    }

    // AC-17: cancelling the resign Task during the first wait → no message, no GET, isSending false
    @Test(.timeLimit(.minutes(1))) func f10b_ac17_cancelDuringWait() async {
        let clock = PollClock(Self.now)
        let sleeper = FakeSleeper(clock: clock, holdAt: 1)
        let mac = RoutedMac(post: Self.accepted, gets: [Self.running, Self.ok])
        let model = Self.pollingModel(mac: mac, clock: clock, sleeper: sleeper)
        let task = Task { await model.resign() }
        await sleeper.waitUntilHeld()
        task.cancel()
        sleeper.release()
        await task.value
        #expect(model.isSending == false)
        #expect(model.resignMessage == nil)
        #expect(await mac.getRequestCount == 0)
        #expect(await mac.postCount == 1)
        #expect(sleeper.calls == [2])
    }
}
@Suite("Settings version text")
struct ResignSettingsVersionTextTests {
    @Test func showsShortVersionOnly() {
        let info: [String: Any] = ["CFBundleShortVersionString": "0.3.0", "CFBundleVersion": "3"]
        #expect(ResignSettingsModel.versionText(info) == "0.3.0")
    }

    @Test func unknownWhenMissingOrEmpty() {
        #expect(ResignSettingsModel.versionText(nil) == "알 수 없음")
        #expect(ResignSettingsModel.versionText(["CFBundleShortVersionString": ""]) == "알 수 없음")
    }
}
#endif
