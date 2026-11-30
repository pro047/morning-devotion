//
//  ResignAPITests.swift
//  MorningDevotionTests
//

#if DEBUG
import Foundation
import Testing
@testable import MorningDevotion

/// Fake Mac server: fixed reply, every request recorded. No network.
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

@MainActor
struct ResignAPITests {

    // MARK: - Helpers

    private static let config = ResignConfig(host: "192.168.0.10", token: "abc")

    private static func seoul() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return calendar
    }

    /// PRD FR-4 example body.
    private static let failedJSON =
        #"{"state":"failed","message":"codesign 실패","installed_expiry":"2026-12-07T01:34:19Z","updated_at":"2026-11-30T01:34:28Z"}"#

    private static let failedStatus = ResignStatus(
        state: "failed", message: "codesign 실패",
        installedExpiry: "2026-12-07T01:34:19Z", updatedAt: "2026-11-30T01:34:28Z")

    private static func body(_ s: String) -> Data { Data(s.utf8) }

    private static func expectRequest(_ request: URLRequest?, method: String, url: String) {
        #expect(request?.httpMethod == method)
        #expect(request?.url?.absoluteString == url)
        #expect(request?.value(forHTTPHeaderField: "Authorization") == "Bearer abc")
        #expect(request?.timeoutInterval == 10)
    }

    // MARK: - AC-5 config reading

    // AC-5: key names
    @Test func ac5_infoKeyNames() {
        #expect(ResignConfig.hostInfoKey == "ResignMacHost")
        #expect(ResignConfig.tokenInfoKey == "ResignToken")
    }

    // AC-5: both non-empty strings → config
    @Test func ac5_readsConfig() {
        #expect(ResignConfig.read(from: ["ResignMacHost": "192.168.0.10", "ResignToken": "abc"]) == Self.config)
    }

    // AC-5: empty / missing / non-string host or token, nil dictionary → nil
    @Test func ac5_invalidConfigIsNil() {
        #expect(ResignConfig.read(from: nil) == nil)
        #expect(ResignConfig.read(from: [:]) == nil)
        #expect(ResignConfig.read(from: ["ResignMacHost": "", "ResignToken": "abc"]) == nil)
        #expect(ResignConfig.read(from: ["ResignMacHost": "192.168.0.10", "ResignToken": ""]) == nil)
        #expect(ResignConfig.read(from: ["ResignToken": "abc"]) == nil)
        #expect(ResignConfig.read(from: ["ResignMacHost": "192.168.0.10"]) == nil)
        #expect(ResignConfig.read(from: ["ResignMacHost": 42, "ResignToken": "abc"]) == nil)
        #expect(ResignConfig.read(from: ["ResignMacHost": "192.168.0.10", "ResignToken": 42]) == nil)
    }

    // MARK: - AC-6 request building

    // AC-6: constants
    @Test func ac6_constants() {
        #expect(ResignAPI.port == 8787)
        #expect(ResignAPI.timeout == 10)
    }

    // AC-6: POST /resign and GET /status with bearer token and 10s timeout
    @Test func ac6_requests() {
        Self.expectRequest(ResignAPI.resignRequest(Self.config), method: "POST", url: "http://192.168.0.10:8787/resign")
        Self.expectRequest(ResignAPI.statusRequest(Self.config), method: "GET", url: "http://192.168.0.10:8787/status")
    }

    // AC-6: host with a space → nil for both
    @Test func ac6_invalidHostIsNil() {
        let bad = ResignConfig(host: "my mac", token: "abc")
        #expect(ResignAPI.resignRequest(bad) == nil)
        #expect(ResignAPI.statusRequest(bad) == nil)
    }

    // AC-6: .local host name
    @Test func ac6_localHostName() {
        let local = ResignConfig(host: "MyMac.local", token: "abc")
        #expect(ResignAPI.resignRequest(local)?.url?.absoluteString == "http://MyMac.local:8787/resign")
        #expect(ResignAPI.statusRequest(local)?.url?.absoluteString == "http://MyMac.local:8787/status")
    }

    // MARK: - AC-7 start outcome mapping and messages

    // AC-7: status code → outcome
    @Test func ac7_startOutcomeMapping() {
        #expect(ResignAPI.startOutcome(statusCode: 202) == .started)
        #expect(ResignAPI.startOutcome(statusCode: 409) == .alreadyRunning)
        #expect(ResignAPI.startOutcome(statusCode: 401) == .unauthorized)
        #expect(ResignAPI.startOutcome(statusCode: 500) == .unexpected(500))
        #expect(ResignAPI.startOutcome(statusCode: 200) == .unexpected(200))
    }

    // AC-7: messages
    @Test func ac7_messages() {
        #expect(ResignStartOutcome.started.message == "갱신을 시작했습니다. 잠시 뒤 앱이 다시 시작됩니다")
        #expect(ResignStartOutcome.alreadyRunning.message == "이미 갱신 중입니다")
        #expect(ResignStartOutcome.unauthorized.message == "토큰이 맞지 않습니다")
        #expect(ResignStartOutcome.unexpected(500).message == "맥 응답 오류 (HTTP 500)")
        #expect(ResignStartOutcome.unexpected(200).message == "맥 응답 오류 (HTTP 200)")
        #expect(ResignStartOutcome.unreachable.message == "맥에 연결할 수 없습니다 (같은 Wi-Fi, 맥 켜짐 확인)")
        #expect(ResignStartOutcome.notConfigured.message == "맥 설정이 없습니다")
    }

    // MARK: - AC-8 client startResign

    // AC-8: config nil → .notConfigured, no request sent
    @Test func ac8_notConfiguredSendsNothing() async {
        let fake = FakeMac(.response(202, Data()))
        let client = ResignClient(config: nil, transport: fake)
        #expect(await client.startResign() == .notConfigured)
        #expect(await fake.requests.isEmpty)
    }

    // AC-8 boundary: config whose request cannot be built → .notConfigured, no request sent
    @Test func ac8_unbuildableRequestSendsNothing() async {
        let fake = FakeMac(.response(202, Data()))
        let client = ResignClient(config: ResignConfig(host: "my mac", token: "abc"), transport: fake)
        #expect(await client.startResign() == .notConfigured)
        #expect(await fake.requests.isEmpty)
    }

    // AC-8: transport throws → .unreachable
    @Test func ac8_timeoutIsUnreachable() async {
        let fake = FakeMac(.failure(URLError(.timedOut)))
        let client = ResignClient(config: Self.config, transport: fake)
        #expect(await client.startResign() == .unreachable)
    }

    // AC-8: 202/409/401 → started/alreadyRunning/unauthorized, one POST /resign recorded
    @Test(arguments: zip([202, 409, 401], [ResignStartOutcome.started, .alreadyRunning, .unauthorized]))
    func ac8_statusCodes(code: Int, expected: ResignStartOutcome) async {
        let fake = FakeMac(.response(code, Self.body(#"{"state":"running"}"#)))
        let client = ResignClient(config: Self.config, transport: fake)
        #expect(await client.startResign() == expected)
        let requests = await fake.requests
        #expect(requests.count == 1)
        Self.expectRequest(requests.first, method: "POST", url: "http://192.168.0.10:8787/resign")
    }

    // MARK: - AC-9 status decoding

    // AC-9: PRD FR-4 example → all four fields
    @Test func ac9_decodesFullStatus() {
        #expect(ResignAPI.decodeStatus(Self.body(Self.failedJSON)) == Self.failedStatus)
    }

    // AC-9: only state → other fields nil
    @Test func ac9_decodesStateOnly() {
        #expect(ResignAPI.decodeStatus(Self.body(#"{"state":"ok"}"#))
                == ResignStatus(state: "ok", message: nil, installedExpiry: nil, updatedAt: nil))
    }

    // AC-9: 409 body has state "running"
    @Test func ac9_decodes409Body() {
        #expect(ResignAPI.decodeStatus(Self.body(#"{"error":"already running","state":"running"}"#))?.state == "running")
    }

    // AC-9: state missing / not JSON / not an object → nil
    @Test func ac9_undecodableIsNil() {
        #expect(ResignAPI.decodeStatus(Self.body(#"{"message":"x"}"#)) == nil)
        #expect(ResignAPI.decodeStatus(Self.body("not json")) == nil)
        #expect(ResignAPI.decodeStatus(Self.body("[]")) == nil)
        #expect(ResignAPI.decodeStatus(Data()) == nil)
    }

    // AC-9 boundary: state not a string → nil
    @Test func ac9_nonStringStateIsNil() {
        #expect(ResignAPI.decodeStatus(Self.body(#"{"state":1}"#)) == nil)
        #expect(ResignAPI.decodeStatus(Self.body(#"{"state":null}"#)) == nil)
    }

    // MARK: - AC-10 client fetchStatus

    // AC-10: 200 + JSON → .loaded, one GET /status recorded
    @Test func ac10_loaded() async {
        let fake = FakeMac(.response(200, Self.body(Self.failedJSON)))
        let client = ResignClient(config: Self.config, transport: fake)
        #expect(await client.fetchStatus() == .loaded(Self.failedStatus))
        let requests = await fake.requests
        #expect(requests.count == 1)
        Self.expectRequest(requests.first, method: "GET", url: "http://192.168.0.10:8787/status")
    }

    // AC-10: 200 + undecodable body → .unreachable
    @Test func ac10_undecodableIsUnreachable() async {
        for text in ["not json", #"{"message":"x"}"#] {
            let client = ResignClient(config: Self.config, transport: FakeMac(.response(200, Self.body(text))))
            #expect(await client.fetchStatus() == .unreachable)
        }
    }

    // AC-10: 401 → .unauthorized (even with a decodable body)
    @Test func ac10_unauthorized() async {
        let client = ResignClient(config: Self.config, transport: FakeMac(.response(401, Self.body(#"{"state":"ok"}"#))))
        #expect(await client.fetchStatus() == .unauthorized)
    }

    // AC-10: 500 → .unreachable (even with a decodable body)
    @Test func ac10_serverErrorIsUnreachable() async {
        let client = ResignClient(config: Self.config, transport: FakeMac(.response(500, Self.body(Self.failedJSON))))
        #expect(await client.fetchStatus() == .unreachable)
    }

    // AC-10: transport throws → .unreachable
    @Test func ac10_throwIsUnreachable() async {
        let client = ResignClient(config: Self.config, transport: FakeMac(.failure(URLError(.cannotConnectToHost))))
        #expect(await client.fetchStatus() == .unreachable)
    }

    // AC-10: config nil → .notConfigured, no request sent
    @Test func ac10_notConfiguredSendsNothing() async {
        let fake = FakeMac(.response(200, Self.body(Self.failedJSON)))
        let client = ResignClient(config: nil, transport: fake)
        #expect(await client.fetchStatus() == .notConfigured)
        #expect(await fake.requests.isEmpty)
    }

    // MARK: - AC-11 status text

    // AC-11: full failed status
    @Test func ac11_describeFull() {
        #expect(ResignStatusText.describe(Self.failedStatus, calendar: Self.seoul()) == "실패 · codesign 실패 · 2026-11-30 10:34")
    }

    // AC-11: ok with nothing else → label only
    @Test func ac11_describeStateOnly() {
        let s = ResignStatus(state: "ok", message: nil, installedExpiry: nil, updatedAt: nil)
        #expect(ResignStatusText.describe(s, calendar: Self.seoul()) == "성공")
    }

    // AC-11: unknown and running state labels
    @Test func ac11_stateLabels() {
        let weird = ResignStatus(state: "weird", message: nil, installedExpiry: nil, updatedAt: nil)
        #expect(ResignStatusText.describe(weird, calendar: Self.seoul()).hasPrefix("알 수 없음"))
        #expect(ResignStatusText.describe(weird, calendar: Self.seoul()) == "알 수 없음")
        let unknown = ResignStatus(state: "unknown", message: nil, installedExpiry: nil, updatedAt: nil)
        #expect(ResignStatusText.describe(unknown, calendar: Self.seoul()) == "알 수 없음")
        let running = ResignStatus(state: "running", message: "m", installedExpiry: nil, updatedAt: nil)
        #expect(ResignStatusText.describe(running, calendar: Self.seoul()).hasPrefix("진행 중"))
        #expect(ResignStatusText.describe(running, calendar: Self.seoul()) == "진행 중 · m")
    }

    // AC-11: non ISO-8601 updatedAt kept as raw text
    @Test func ac11_rawUpdatedAt() {
        let s = ResignStatus(state: "failed", message: "codesign 실패", installedExpiry: nil, updatedAt: "yesterday")
        let text = ResignStatusText.describe(s, calendar: Self.seoul())
        #expect(text.hasSuffix(" · yesterday"))
        #expect(text == "실패 · codesign 실패 · yesterday")
    }

    // AC-11 boundary: empty message omitted (no double separator)
    @Test func ac11_emptyMessageOmitted() {
        let s = ResignStatus(state: "ok", message: "", installedExpiry: nil, updatedAt: "2026-11-30T01:34:28Z")
        #expect(ResignStatusText.describe(s, calendar: Self.seoul()) == "성공 · 2026-11-30 10:34")
    }

    // AC-11: text(for:) for every outcome
    @Test func ac11_textForOutcome() {
        let cal = Self.seoul()
        #expect(ResignStatusText.text(for: .loaded(Self.failedStatus), calendar: cal) == "실패 · codesign 실패 · 2026-11-30 10:34")
        #expect(ResignStatusText.text(for: .unauthorized, calendar: cal) == "토큰이 맞지 않습니다")
        #expect(ResignStatusText.text(for: .unreachable, calendar: cal) == "맥에 연결할 수 없습니다 (같은 Wi-Fi, 맥 켜짐 확인)")
        #expect(ResignStatusText.text(for: .notConfigured, calendar: cal) == "맥 설정이 없습니다")
    }
}
#endif
