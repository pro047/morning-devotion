//
//  FailureTraceTests.swift
//  MorningDevotionTests
//
//  F-11: failure causes, per-cause messages, failure log (DESIGN §5 AC-1 … AC-17).
//

import Foundation
import Testing
@testable import MorningDevotion

/// Unknown-cause test error. Must stay at file top level: its type name "F11OtherError" is the expected value.
struct F11OtherError: Error {}

// MARK: - Fakes (no network)

/// Fake homepage + bskorea. Search URL → `search` table by `search=` (unknown → `defaultSearch`).
/// Article URL → `article` table by `no=` (unknown → URLError(.fileDoesNotExist)).
/// Bible URL → `bible` table by `chap=` (unknown → URLError(.fileDoesNotExist)).
private actor F11Homepage: DevotionHTMLFetching {
    enum Reply: Sendable {
        case html(String)
        case failure(any Error)
    }

    private var search: [String: Reply]
    private var article: [Int: Reply]
    private var bible: [Int: Reply]
    private let defaultSearch: String
    private(set) var requested: [URL] = []
    /// When set, bible requests park until `openBibleGate()`.
    private var bibleGateClosed = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    init(search: [String: Reply] = [:], article: [Int: Reply] = [:], bible: [Int: Reply] = [:], defaultSearch: String) {
        self.search = search
        self.article = article
        self.bible = bible
        self.defaultSearch = defaultSearch
    }

    func setSearch(_ date: String, _ reply: Reply) { search[date] = reply }
    func setArticle(_ no: Int, _ reply: Reply) { article[no] = reply }
    func setBible(_ chap: Int, _ reply: Reply) { bible[chap] = reply }

    var parkedCount: Int { parked.count }
    func closeBibleGate() { bibleGateClosed = true }
    func openBibleGate() {
        bibleGateClosed = false
        let pending = parked
        parked = []
        pending.forEach { $0.resume() }
    }
    private func park(_ c: CheckedContinuation<Void, Never>) { parked.append(c) }

    func fetchHTML(from url: URL) async throws -> String {
        requested.append(url)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let reply: Reply
        if let noText = items.first(where: { $0.name == "no" })?.value, let no = Int(noText) {
            guard let r = article[no] else { throw URLError(.fileDoesNotExist) }
            reply = r
        } else if let date = items.first(where: { $0.name == "search" })?.value {
            reply = search[date] ?? .html(defaultSearch)
        } else if items.contains(where: { $0.name == "book" }),
                  let chapText = items.first(where: { $0.name == "chap" })?.value, let chap = Int(chapText) {
            if bibleGateClosed {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in self.park(c) }
            }
            guard let r = bible[chap] else { throw URLError(.fileDoesNotExist) }
            reply = r
        } else {
            throw URLError(.badURL)
        }
        switch reply {
        case .html(let html): return html
        case .failure(let error): throw error
        }
    }
}

/// Fake YouTube searcher: one fixed reply, records requests.
private actor F11YouTube: YouTubeSearchFetching {
    enum Reply: Sendable {
        case data(Data)
        case failure(any Error)
    }

    private let reply: Reply
    private(set) var requested: [URL] = []

    init(_ reply: Reply) { self.reply = reply }

    func fetchSearchResponse(from url: URL) async throws -> Data {
        requested.append(url)
        switch reply {
        case .data(let data): return data
        case .failure(let error): throw error
        }
    }
}

/// One isolated UserDefaults suite holding both reading progress and the failure log.
@MainActor
private final class F11Env {
    let suiteName = "test.\(UUID().uuidString)"
    let defaults: UserDefaults
    let store: ReadingProgressStore
    let failureLog: FailureLogStore
    let calendar: Calendar
    static let fixedNow = Date(timeIntervalSince1970: 1_797_000_000)

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suiteName))
        store = ReadingProgressStore(defaults: defaults)
        let fixed = Self.fixedNow
        failureLog = FailureLogStore(defaults: defaults, now: { fixed })
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        self.calendar = calendar
    }

    func devotionModel(testament: Testament, entry: DevotionEntry,
                       homepage: F11Homepage, youtube: F11YouTube, apiKey: String? = nil) -> DevotionScreenModel {
        DevotionScreenModel(
            testament: testament,
            entry: entry,
            store: store,
            fetcher: homepage,
            searcher: youtube,
            apiKey: apiKey,
            failureLog: failureLog
        )
    }

    func mainModel(homepage: F11Homepage, youtube: F11YouTube) throws -> MainScreenModel {
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 7)))
        return MainScreenModel(
            store: store,
            fetcher: homepage,
            searcher: youtube,
            apiKey: nil,
            calendar: calendar,
            now: { now },
            failureLog: failureLog
        )
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
    }
}

// MARK: - Pure parts (AC-1, AC-2, AC-3, AC-15, AC-17)

struct FailureTraceTests {

    private static func decodingError() -> any Error {
        do {
            _ = try JSONDecoder().decode([String].self, from: Data("not json".utf8))
        } catch {
            return error
        }
        return F11OtherError()   // unreachable: "not json" never decodes
    }

    // AC-1: FailureCause.from classifies every known error shape; anything else is .unknown(typeName:)
    @Test func ac1_causeFromError() {
        #expect(FailureCause.from(URLError(.notConnectedToInternet)) == .connection)
        #expect(FailureCause.from(URLError(.timedOut)) == .connection)
        #expect(FailureCause.from(NSError(domain: NSURLErrorDomain, code: -1009)) == .connection)
        #expect(FailureCause.from(DevotionLoadError.badStatus(500)) == .httpStatus(500))
        #expect(FailureCause.from(DevotionLoadError.notUTF8) == .notUTF8)
        #expect(FailureCause.from(DevotionLoadError.missingArticleNumber) == .missingArticleNumber)
        #expect(FailureCause.from(DevotionLoadError.invalidURL) == .invalidURL)
        #expect(FailureCause.from(DevotionLoadError.unparseable) == .parse(.unspecified))
        #expect(FailureCause.from(YouTubeSearchError.badStatus(403)) == .httpStatus(403))
        #expect(FailureCause.from(Self.decodingError()) == .parse(.videoResponse))
        #expect(FailureCause.from(F11OtherError()) == .unknown(typeName: "F11OtherError"))
        #expect(FailureCause.from(CancellationError()) == .unknown(typeName: "CancellationError"))
    }

    // AC-1 boundary: a non-URL NSError is not a connection failure
    @Test func ac1_cocoaNSErrorIsUnknown() {
        let cause = FailureCause.from(NSError(domain: NSCocoaErrorDomain, code: 4))
        #expect(cause == .unknown(typeName: "NSError"))
        #expect(cause.kind == .unreadable)
    }

    // AC-2: kind mapping (connection / response / unreadable incl. unknown)
    @Test func ac2_causeKind() {
        #expect(FailureCause.connection.kind == .connection)
        #expect(FailureCause.httpStatus(404).kind == .response(status: 404))
        #expect(FailureCause.httpStatus(500).kind == .response(status: 500))
        #expect(FailureCause.notUTF8.kind == .unreadable)
        let stages: [ParseStage] = [.articleBodyDiv, .articlePassageLabel, .bibleNoVerses,
                                    .bibleVerseRange, .videoResponse, .unspecified]
        for stage in stages {
            #expect(FailureCause.parse(stage).kind == .unreadable, "stage \(stage.rawValue)")
        }
        #expect(FailureCause.missingArticleNumber.kind == .unreadable)
        #expect(FailureCause.missingBookCode.kind == .unreadable)
        #expect(FailureCause.invalidURL.kind == .unreadable)
        #expect(FailureCause.unknown(typeName: "X").kind == .unreadable)
    }

    // AC-2: cause labels (record text)
    @Test func ac2_causeLabels() {
        #expect(FailureCause.unknown(typeName: "F11OtherError").label == "알 수 없는 오류 (F11OtherError)")
        #expect(FailureCause.parse(.articlePassageLabel).label == "파싱 실패 · 본문 라벨 없음")
        #expect(FailureCause.httpStatus(500).label == "HTTP 500")
        #expect(FailureCause.connection.label == "요청 실패")
        #expect(FailureCause.notUTF8.label == "UTF-8 아님")
        #expect(FailureCause.missingArticleNumber.label == "글 번호 없음")
        #expect(FailureCause.missingBookCode.label == "책 코드 없음")
        #expect(FailureCause.invalidURL.label == "URL 만들기 실패")
    }

    // AC-2 boundary: every parse stage label, as "파싱 실패 · <label>"
    @Test func ac2_parseStageLabels() {
        #expect(ParseStage.articleBodyDiv.label == "본문 div 없음")
        #expect(ParseStage.articlePassageLabel.label == "본문 라벨 없음")
        #expect(ParseStage.bibleNoVerses.label == "절 없음")
        #expect(ParseStage.bibleVerseRange.label == "절 범위 없음")
        #expect(ParseStage.videoResponse.label == "응답 해석 실패")
        #expect(ParseStage.unspecified.label == "단계 미상")
        #expect(FailureCause.parse(.bibleVerseRange).label == "파싱 실패 · 절 범위 없음")
        #expect(FailureCause.parse(.unspecified).label == "파싱 실패 · 단계 미상")
    }

    // AC-3: 5 surfaces × 3 kinds = 15 cells, exact text (PRD US-4 table)
    @Test func ac3_messageTable() {
        let connection = "인터넷 연결을 확인해 주세요"
        let expected: [(FailureSurface, FailureKind, String)] = [
            (.main, .connection, connection),
            (.main, .response(status: 500), "교회 홈페이지가 응답하지 않아요 (HTTP 500)"),
            (.main, .unreadable, "묵상 목록을 읽지 못했어요"),
            (.move, .connection, connection),
            (.move, .response(status: 500), "교회 홈페이지가 응답하지 않아요 (HTTP 500)"),
            (.move, .unreadable, "묵상 목록을 읽지 못했어요"),
            (.article, .connection, connection),
            (.article, .response(status: 500), "교회 홈페이지가 응답하지 않아요 (HTTP 500)"),
            (.article, .unreadable, "이 묵상 글을 읽지 못했어요"),
            (.video, .connection, connection),
            (.video, .response(status: 500), "유튜브 검색이 응답하지 않아요 (HTTP 500)"),
            (.video, .unreadable, "영상 검색 결과를 읽지 못했어요"),
            (.bible, .connection, connection),
            (.bible, .response(status: 500), "성경 사이트가 응답하지 않아요 (HTTP 500)"),
            (.bible, .unreadable, "성경 본문을 읽지 못했어요"),
        ]
        #expect(expected.count == 15)
        for (surface, kind, text) in expected {
            #expect(FailureMessage.text(kind, on: surface) == text, "\(surface.rawValue) \(kind)")
        }
    }

    // AC-3 boundary: the status code in the message is the given one, not a fixed 500
    @Test func ac3_statusCodeIsInterpolated() {
        #expect(FailureMessage.text(.response(status: 403), on: .video) == "유튜브 검색이 응답하지 않아요 (HTTP 403)")
        #expect(FailureMessage.text(.response(status: 503), on: .move) == "교회 홈페이지가 응답하지 않아요 (HTTP 503)")
        #expect(FailureMessage.text(.response(status: 404), on: .bible) == "성경 사이트가 응답하지 않아요 (HTTP 404)")
    }

    // AC-3 / AC-7 / AC-9 / AC-12: state enums carry the cause and use the per-surface table
    @Test func ac3_stateMessagesFollowCause() {
        #expect(MainRowState.networkError(.connection).message == "인터넷 연결을 확인해 주세요")
        #expect(MainRowState.networkError(.httpStatus(500)).message == "교회 홈페이지가 응답하지 않아요 (HTTP 500)")
        #expect(MainRowState.networkError(.notUTF8).message == "묵상 목록을 읽지 못했어요")
        #expect(DevotionScreenState.networkError(.connection).message == "인터넷 연결을 확인해 주세요")
        #expect(DevotionScreenState.networkError(.httpStatus(500)).message == "교회 홈페이지가 응답하지 않아요 (HTTP 500)")
        #expect(DevotionScreenState.networkError(.unknown(typeName: "X")).message == "이 묵상 글을 읽지 못했어요")
        #expect(VideoSlot.networkError(.connection).message == "인터넷 연결을 확인해 주세요")
        #expect(VideoSlot.networkError(.httpStatus(403)).message == "유튜브 검색이 응답하지 않아요 (HTTP 403)")
        #expect(VideoSlot.networkError(.parse(.videoResponse)).message == "영상 검색 결과를 읽지 못했어요")
        #expect(VideoSlot.notFound.message == "영상을 찾지 못했습니다")
        let failed = BibleSheetState.failed(title: "잠언 23:24-35", cause: .parse(.bibleNoVerses))
        #expect(failed.message == "성경 본문을 읽지 못했어요")
        #expect(failed.title == "잠언 23:24-35")
        #expect(failed.isPresented == true)
    }

    // AC-15: settings section copy and line format (KST)
    @Test func ac15_historyLines() throws {
        #expect(FailureHistory.title == "최근 실패")
        #expect(FailureHistory.emptyText == "실패 기록 없음")
        var kst = Calendar(identifier: .gregorian)
        kst.timeZone = TimeZone(identifier: "Asia/Seoul")!
        #expect(FailureHistory.lines([], calendar: kst) == [])

        let at = try #require(kst.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 14, minute: 3)))
        let first = FailureRecord(date: at, surface: .article, cause: .parse(.articlePassageLabel),
                                  identifier: "no=11518 2020/08/04 요한복음 11:28-44")
        #expect(first.line(calendar: kst)
            == "12/11 14:03 · 본문 · 파싱 실패 · 본문 라벨 없음 · no=11518 2020/08/04 요한복음 11:28-44")

        let earlier = try #require(kst.date(from: DateComponents(year: 2026, month: 1, day: 5, hour: 9, minute: 7)))
        let second = FailureRecord(date: earlier, surface: .main, cause: .httpStatus(500), identifier: "after=2025/09/10")
        #expect(second.line(calendar: kst) == "01/05 09:07 · 메인 · HTTP 500 · after=2025/09/10")

        let lines = FailureHistory.lines([first, second], calendar: kst)
        #expect(lines == [first.line(calendar: kst), second.line(calendar: kst)])
        let reversed = FailureHistory.lines([second, first], calendar: kst)
        #expect(reversed == [second.line(calendar: kst), first.line(calendar: kst)])
    }

    // AC-15 boundary: the line uses the given calendar's time zone (05:03 UTC == 14:03 KST)
    @Test func ac15_lineUsesCalendarTimeZone() throws {
        var kst = Calendar(identifier: .gregorian)
        kst.timeZone = TimeZone(identifier: "Asia/Seoul")!
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let at = try #require(kst.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 14, minute: 3)))
        let record = FailureRecord(date: at, surface: .video, cause: .connection, identifier: "2020/07/13 요한복음 5:30-47")
        #expect(record.line(calendar: kst) == "12/11 14:03 · 영상 · 요청 실패 · 2020/07/13 요한복음 5:30-47")
        #expect(record.line(calendar: utc) == "12/11 05:03 · 영상 · 요청 실패 · 2020/07/13 요한복음 5:30-47")
    }

    // AC-17: os.Logger category / subsystem / message (pure part)
    @Test func ac17_logLine() {
        #expect(FailureSurface.main.rawValue == "main")
        #expect(FailureSurface.move.rawValue == "move")
        #expect(FailureSurface.article.rawValue == "article")
        #expect(FailureSurface.video.rawValue == "video")
        #expect(FailureSurface.bible.rawValue == "bible")
        #expect(FailureSurface.allCases.count == 5)
        #expect(FailureLogStore.subsystem == "com.pro047.morningdevotion")
        let d = Date(timeIntervalSince1970: 0)
        #expect(FailureRecord(date: d, surface: .main, cause: .httpStatus(500), identifier: "after=2025/09/10").logLine
            == "HTTP 500 · after=2025/09/10")
        #expect(FailureRecord(date: d, surface: .main, cause: .unknown(typeName: "F11OtherError"),
                              identifier: "after=2025/09/10").logLine
            == "알 수 없는 오류 (F11OtherError) · after=2025/09/10")
    }

    // AC-15 / AC-17: surface display names used in the settings line
    @Test func ac15_surfaceDisplayNames() {
        #expect(FailureSurface.main.displayName == "메인")
        #expect(FailureSurface.move.displayName == "이동")
        #expect(FailureSurface.article.displayName == "본문")
        #expect(FailureSurface.video.displayName == "영상")
        #expect(FailureSurface.bible.displayName == "성경")
    }

    // AC-5 / AC-7 / AC-8 / AC-9 / AC-12: identifier formats (US-1) — built only from entry / passage values
    @Test func identifiers() {
        let d0910 = DevotionDate(year: 2025, month: 9, day: 10)
        let d0911 = DevotionDate(year: 2025, month: 9, day: 11)
        #expect(FailureIdentifier.main(after: d0910) == "after=2025/09/10")
        #expect(FailureIdentifier.move(from: d0911, .next) == "from=2025/09/11 next")
        #expect(FailureIdentifier.move(from: d0911, .previous) == "from=2025/09/11 previous")
        #expect(FailureIdentifier.reveal(on: d0910) == "on=2025/09/10")

        let p = Passage(book: "요한복음", chapter: 11, startVerse: 28, endChapter: 11, endVerse: 44)
        let e = DevotionEntry(date: DevotionDate(year: 2020, month: 8, day: 4), weekday: "화",
                              passageText: "요한복음 11:28-44", passage: p, author: nil, articleNo: 11518)
        #expect(FailureIdentifier.article(e) == "no=11518 2020/08/04 요한복음 11:28-44")
        let noNumber = DevotionEntry(date: e.date, weekday: "화", passageText: "요한복음 11:28-44",
                                     passage: p, author: nil, articleNo: nil)
        #expect(FailureIdentifier.article(noNumber) == "no=- 2020/08/04 요한복음 11:28-44")
        #expect(FailureIdentifier.video(e) == "2020/08/04 요한복음 11:28-44")

        #expect(FailureIdentifier.bible(Passage(book: "잠언", chapter: 23, startVerse: 24, endChapter: 23, endVerse: 35),
                                        title: "잠언 23:24-35") == "pro 23 잠언 23:24-35")
        #expect(FailureIdentifier.bible(Passage(book: "잠언", chapter: 23, startVerse: 30, endChapter: 24, endVerse: 3),
                                        title: "잠언 23:30-24:3") == "pro 23-24 잠언 23:30-24:3")
        #expect(FailureIdentifier.bible(Passage(book: "고린도전", chapter: 1, startVerse: 1, endChapter: 1, endVerse: 3),
                                        title: "고린도전 1:1-3") == "book=고린도전 고린도전 1:1-3")
    }
}

// MARK: - Parser / loader / finder results (AC-4, AC-9 unit, AC-11)

struct FailureTraceLoaderTests {

    private static let label11518 = "<span style='font-weight:bold;font-size:12px;'>본  문</span>"

    private static func pro23() throws -> String { try FixtureLoader.html("bskorea-GAE-pro-23") }

    private static func p(_ book: String, _ c: Int, _ s: Int, _ ec: Int, _ ev: Int) -> Passage {
        Passage(book: book, chapter: c, startVerse: s, endChapter: ec, endVerse: ev)
    }

    // AC-4: parseResult tells which step gave up; parse(html:) nil-ness matches
    @Test func ac4_parseResult() throws {
        let original = try FixtureLoader.html("cast-body-11518")
        try #require(original.contains(Self.label11518))
        let noLabel = original.replacingOccurrences(of: Self.label11518, with: "")

        let ok = DevotionArticleParser.parseResult(html: original)
        guard case .success(let article) = ok else {
            Issue.record("original 11518 must parse, got \(ok)")
            return
        }
        #expect(DevotionArticleParser.parse(html: original) == article)

        // F-13 US-3: without the label the whole body is the text
        let whole = try #require(DevotionArticleParser.parse(html: noLabel))
        #expect(whole.isMissingPassageLabel && !article.isMissingPassageLabel)
        #expect(whole.sermon.hasSuffix(article.sermon))

        #expect(DevotionArticleParser.parseResult(html: "<html></html>") == .failure(.articleBodyDiv))
        #expect(DevotionArticleParser.parse(html: "<html></html>") == nil)
    }

    // AC-4 boundary: empty string → no body div
    @Test func ac4_emptyHTMLIsBodyDiv() {
        #expect(DevotionArticleParser.parseResult(html: "") == .failure(.articleBodyDiv))
        #expect(DevotionArticleParser.parse(html: "") == nil)
    }

    // AC-9 (unit): findVideo keeps the cause in .searchFailed
    @Test(arguments: [0, 1, 2])
    func ac9_findVideoKeepsCause(kind: Int) async throws {
        let entry = try #require(DevotionTitleParser.parse("2020/07/13(월) “요한복음 5:30-47” / 작성: 박성호"))
        let searcher: F11YouTube
        let expected: FailureCause
        switch kind {
        case 0: searcher = F11YouTube(.failure(URLError(.notConnectedToInternet))); expected = .connection
        case 1: searcher = F11YouTube(.failure(YouTubeSearchError.badStatus(403))); expected = .httpStatus(403)
        default: searcher = F11YouTube(.data(Data("not json".utf8))); expected = .parse(.videoResponse)
        }
        let result = await DevotionVideoFinder.findVideo(for: entry, apiKey: "k", using: searcher)
        #expect(result == .searchFailed(expected))
        #expect(await searcher.requested.count == 1)
    }

    // AC-9 boundary: an unknown searcher error is kept as .unknown (not .connection)
    @Test func ac9_findVideoUnknownError() async throws {
        let entry = try #require(DevotionTitleParser.parse("2020/07/13(월) “요한복음 5:30-47” / 작성: 박성호"))
        let result = await DevotionVideoFinder.findVideo(
            for: entry, apiKey: "k", using: F11YouTube(.failure(F11OtherError())))
        #expect(result == .searchFailed(.unknown(typeName: "F11OtherError")))
    }

    // AC-11: loadResult names the cause; requests as before; load() stays nil on every failure
    @Test(arguments: [0, 1, 2, 3])
    func ac11_loadResultFetchAndParseFailures(kind: Int) async throws {
        let passage: Passage
        let reply: F11Homepage.Reply
        let expected: FailureCause
        switch kind {
        case 0:
            passage = Self.p("잠언", 23, 24, 23, 35); reply = .failure(URLError(.notConnectedToInternet)); expected = .connection
        case 1:
            passage = Self.p("잠언", 23, 24, 23, 35); reply = .failure(DevotionLoadError.badStatus(500)); expected = .httpStatus(500)
        case 2:
            passage = Self.p("잠언", 23, 24, 23, 35); reply = .html("<html></html>"); expected = .parse(.bibleNoVerses)
        default:
            passage = Self.p("잠언", 23, 30, 23, 36); reply = .html(try Self.pro23()); expected = .parse(.bibleVerseRange)
        }
        let bible = F11Homepage(bible: [23: reply], defaultSearch: "")
        let result = await BiblePassageLoader.loadResult(passage, title: "t", using: bible)
        #expect(result == .failure(expected))
        #expect(await bible.requested.count == 1)

        let legacy = F11Homepage(bible: [23: reply], defaultSearch: "")
        #expect(await BiblePassageLoader.load(passage, title: "t", using: legacy) == nil)
    }

    // AC-11: failures decided before any request (book code, reversed chapters)
    @Test func ac11_loadResultWithoutRequest() async throws {
        let bible = F11Homepage(bible: [23: .html(try Self.pro23())], defaultSearch: "")
        let noBook = await BiblePassageLoader.loadResult(Self.p("고린도전", 1, 1, 1, 3), title: "고린도전 1:1-3", using: bible)
        #expect(noBook == .failure(.missingBookCode))
        let reversed = await BiblePassageLoader.loadResult(Self.p("잠언", 24, 1, 23, 5), title: "x", using: bible)
        #expect(reversed == .failure(.parse(.bibleVerseRange)))
        #expect(await bible.requested.count == 0)
        #expect(await BiblePassageLoader.load(Self.p("고린도전", 1, 1, 1, 3), title: "x", using: bible) == nil)
        #expect(await BiblePassageLoader.load(Self.p("잠언", 24, 1, 23, 5), title: "x", using: bible) == nil)
        #expect(await bible.requested.count == 0)
    }

    // AC-11: unknown fetch error → .unknown(typeName:)
    @Test func ac11_loadResultUnknownError() async throws {
        let bible = F11Homepage(bible: [23: .failure(F11OtherError())], defaultSearch: "")
        let result = await BiblePassageLoader.loadResult(Self.p("잠언", 23, 24, 23, 35), title: "잠언 23:24-35", using: bible)
        #expect(result == .failure(.unknown(typeName: "F11OtherError")))
        #expect(await BiblePassageLoader.load(Self.p("잠언", 23, 24, 23, 35), title: "잠언 23:24-35", using: bible) == nil)
    }

    // AC-11: success equals load()
    @Test func ac11_loadResultSuccessMatchesLoad() async throws {
        let bible = F11Homepage(bible: [23: .html(try Self.pro23())], defaultSearch: "")
        let passage = Self.p("잠언", 23, 24, 23, 35)
        let result = await BiblePassageLoader.loadResult(passage, title: "잠언 23:24-35", using: bible)
        let legacy = try #require(await BiblePassageLoader.load(passage, title: "잠언 23:24-35", using: bible))
        #expect(result == .success(legacy))
        #expect(legacy.title == "잠언 23:24-35")
        #expect(await bible.requested.count == 2)
    }

    // AC-11 boundary: two chapters, the second fails → stops there with that cause (requests 23 then 24)
    @Test func ac11_secondChapterFailureStops() async throws {
        let bible = F11Homepage(bible: [23: .html(try Self.pro23()), 24: .failure(DevotionLoadError.badStatus(502))],
                                defaultSearch: "")
        let result = await BiblePassageLoader.loadResult(Self.p("잠언", 23, 30, 24, 3), title: "잠언 23:30-24:3", using: bible)
        #expect(result == .failure(.httpStatus(502)))
        let chaps = await bible.requested.map {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "chap" })?.value
        }
        #expect(chaps == ["23", "24"])
    }
}

// MARK: - Failure log store (AC-13, AC-14)

struct FailureLogStoreTests {

    private static func suite() throws -> (String, UserDefaults) {
        let name = "test.\(UUID().uuidString)"
        return (name, try #require(UserDefaults(suiteName: name)))
    }

    // AC-13: capacity 20, oldest dropped, newest first
    @Test func ac13_capacityAndOrder() throws {
        let (name, defaults) = try Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(FailureLogStore.capacity == 20)
        #expect(FailureLogStore.key == "failureLog.records")
        var tick = 0.0
        let store = FailureLogStore(defaults: defaults, now: {
            tick += 60
            return Date(timeIntervalSince1970: 1_797_000_000 + tick)
        })
        for i in 0...20 {
            store.record(.main, .connection, identifier: "#\(i)")
        }
        let recent = store.recent()
        #expect(recent.count == 20)
        #expect(!recent.contains(where: { $0.identifier == "#0" }))
        #expect(recent.first?.identifier == "#20")
        #expect(recent.map(\.identifier) == (1...20).reversed().map { "#\($0)" })
    }

    // AC-13 boundary: nothing stored → []; one record → that record with now(), surface, cause
    @Test func ac13_emptyAndSingle() throws {
        let (name, defaults) = try Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let at = Date(timeIntervalSince1970: 1_797_000_000)
        let store = FailureLogStore(defaults: defaults, now: { at })
        #expect(store.recent() == [])
        store.record(.bible, .httpStatus(500), identifier: "pro 23 잠언 23:24-35")
        #expect(store.recent() == [FailureRecord(date: at, surface: .bible, cause: .httpStatus(500),
                                                 identifier: "pro 23 잠언 23:24-35")])
    }

    // AC-13 boundary: identical failures are kept as separate records
    @Test func ac13_duplicatesKept() throws {
        let (name, defaults) = try Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = FailureLogStore(defaults: defaults, now: { Date(timeIntervalSince1970: 1_797_000_000) })
        store.record(.main, .connection, identifier: "after=2025/09/10")
        store.record(.main, .connection, identifier: "after=2025/09/10")
        #expect(store.recent().count == 2)
    }

    // AC-14: a new store on the same suite reads the same records (valued causes round-trip)
    @Test func ac14_persistsAcrossInstances() throws {
        let (name, defaults) = try Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let at = Date(timeIntervalSince1970: 1_797_000_000)
        let first = FailureLogStore(defaults: defaults, now: { at })
        first.record(.article, .parse(.articlePassageLabel), identifier: "no=11518 2020/08/04 요한복음 11:28-44")
        first.record(.main, .httpStatus(500), identifier: "after=2025/09/10")
        first.record(.video, .unknown(typeName: "F11OtherError"), identifier: "2020/07/13 요한복음 5:30-47")

        let second = FailureLogStore(defaults: defaults)
        #expect(second.recent() == first.recent())
        #expect(second.recent().map(\.cause) == [
            .unknown(typeName: "F11OtherError"), .httpStatus(500), .parse(.articlePassageLabel),
        ])
        #expect(second.recent().map(\.surface) == [.video, .main, .article])
        #expect(second.recent().allSatisfy { $0.date == at })
    }

    // AC-14: undecodable stored data → []
    @Test func ac14_corruptDataIsEmpty() throws {
        let (name, defaults) = try Self.suite()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Data("x".utf8), forKey: FailureLogStore.key)
        #expect(FailureLogStore(defaults: defaults).recent() == [])
    }
}

// MARK: - Screen models (AC-5 … AC-10, AC-12, AC-16)

@MainActor
struct FailureTraceModelTests {

    private static func html(_ name: String) throws -> String { try FixtureLoader.html(name) }
    private static func emptyPage() throws -> String { try html("cast-search-date-20250914") }

    private static func listEntry(_ name: String, _ date: DevotionDate) throws -> DevotionEntry {
        let entries = DevotionListParser.parseEntries(fromHTML: try html(name))
        return try #require(entries.first(where: { $0.date == date }))
    }

    /// Old 2025/09/11 잠언 23:24-35 #15155.
    private static func oldEntry() throws -> DevotionEntry {
        let e = try listEntry("cast-search-proverbs-23", DevotionDate(year: 2025, month: 9, day: 11))
        try #require(e.articleNo == 15155)
        try #require(e.passageText == "잠언 23:24-35")
        return e
    }

    /// New 2020/07/13 요한복음 5:30-47 #11480.
    private static func newEntry() throws -> DevotionEntry {
        let e = try listEntry("cast-search-john-5", DevotionDate(year: 2020, month: 7, day: 13))
        try #require(e.articleNo == 11480)
        try #require(e.passageText == "요한복음 5:30-47")
        return e
    }

    private static func noVideo() throws -> F11YouTube {
        F11YouTube(.data(try FixtureLoader.data("yt-search-20200714", ext: "json")))
    }

    private static func content(_ state: DevotionScreenState) -> DevotionScreenContent? {
        if case .showing(let c) = state { return c }
        return nil
    }

    // MARK: AC-5 article

    // AC-5 (a)(b)(c)(e): article failure → state carries the cause, one .article record, per-cause message
    @Test(arguments: [0, 1, 2, 3])
    func ac5_articleFailureCauses(kind: Int) async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let reply: F11Homepage.Reply
        let cause: FailureCause
        let message: String
        switch kind {
        case 0:
            reply = .failure(URLError(.notConnectedToInternet)); cause = .connection
            message = "인터넷 연결을 확인해 주세요"
        case 1:
            reply = .failure(DevotionLoadError.badStatus(500)); cause = .httpStatus(500)
            message = "교회 홈페이지가 응답하지 않아요 (HTTP 500)"
        case 2:
            reply = .html("<html></html>"); cause = .parse(.articleBodyDiv)
            message = "이 묵상 글을 읽지 못했어요"
        default:
            reply = .failure(F11OtherError()); cause = .unknown(typeName: "F11OtherError")
            message = "이 묵상 글을 읽지 못했어요"
        }
        let homepage = F11Homepage(article: [15155: reply], defaultSearch: try Self.emptyPage())
        let model = env.devotionModel(testament: .oldTestament, entry: try Self.oldEntry(),
                                      homepage: homepage, youtube: try Self.noVideo())
        await model.load()

        #expect(model.state == .networkError(cause))
        #expect(model.state.message == message)
        #expect(model.showsCapsule == false)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .article)
        #expect(records.first?.cause == cause)
        #expect(records.first?.identifier == "no=15155 2025/09/11 잠언 23:24-35")
        #expect(records.first?.date == F11Env.fixedNow)
    }

    // AC-5 (c)(e): retry after a read failure still recovers to .showing (and success adds no record)
    @Test(arguments: [0, 1])
    func ac5_retryRecovers(kind: Int) async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let first: F11Homepage.Reply = kind == 0 ? .html("<html></html>") : .failure(F11OtherError())
        let homepage = F11Homepage(article: [15155: first], defaultSearch: try Self.emptyPage())
        let model = env.devotionModel(testament: .oldTestament, entry: try Self.oldEntry(),
                                      homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        #expect(env.failureLog.recent().count == 1)

        await homepage.setArticle(15155, .html(try Self.html("cast-body-15155")))
        await model.retry()

        #expect(Self.content(model.state)?.entry.articleNo == 15155)
        #expect(model.state.message == nil)
        #expect(env.failureLog.recent().count == 1)
    }

    // AC-5 (d): no article number → .missingArticleNumber, nothing requested, identifier "no=-"
    @Test func ac5_missingArticleNumber() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(defaultSearch: try Self.emptyPage())
        let entry = DevotionEntry(date: DevotionDate(year: 2025, month: 9, day: 11), weekday: "목",
                                  passageText: "잠언 23:24-35", passage: nil, author: nil, articleNo: nil)
        let model = env.devotionModel(testament: .oldTestament, entry: entry,
                                      homepage: homepage, youtube: try Self.noVideo())
        await model.load()

        #expect(model.state == .networkError(.missingArticleNumber))
        #expect(model.state.message == "이 묵상 글을 읽지 못했어요")
        #expect(await homepage.requested.count == 0)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .article)
        #expect(records.first?.cause == .missingArticleNumber)
        #expect(records.first?.identifier == "no=- 2025/09/11 잠언 23:24-35")
    }

    // AC-5 boundary: the devotion model built by MainScreenModel records into the same failure log
    @Test func ac5_makeScreenModelSharesFailureLog() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(search: ["2025/09/11": .html(try Self.html("cast-search-proverbs-23"))],
                                   article: [15155: .html("<html></html>")],
                                   defaultSearch: try Self.emptyPage())
        let main = try env.mainModel(homepage: homepage, youtube: try Self.noVideo())
        await main.load()
        #expect(env.failureLog.recent().count == 0)
        let screen = try #require(main.makeScreenModel(for: .oldTestament))
        await screen.load()

        #expect(screen.state == .networkError(.parse(.articleBodyDiv)))
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .article)
        #expect(records.first?.identifier == "no=15155 2025/09/11 잠언 23:24-35")
    }

    // MARK: AC-6 the 2026-12-11 case

    // AC-6: label-less 11518 → recorded as .parse(.articlePassageLabel); since F-13 US-3 the post opens anyway
    @Test func ac6_case20261211() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let label = "<span style='font-weight:bold;font-size:12px;'>본  문</span>"
        let original = try Self.html("cast-body-11518")
        try #require(original.contains(label))
        let broken = original.replacingOccurrences(of: label, with: "")
        let entry = DevotionEntry(
            date: DevotionDate(year: 2020, month: 8, day: 4), weekday: "화", passageText: "요한복음 11:28-44",
            passage: Passage(book: "요한복음", chapter: 11, startVerse: 28, endChapter: 11, endVerse: 44),
            author: nil, articleNo: 11518)
        let homepage = F11Homepage(article: [11518: .html(broken)], defaultSearch: try Self.emptyPage())
        let model = env.devotionModel(testament: .newTestament, entry: entry,
                                      homepage: homepage, youtube: try Self.noVideo())
        await model.load()

        guard case .showing(let content) = model.state else {
            Issue.record("expected .showing, got \(model.state)")
            return
        }
        #expect(content.bodyText.contains("나사로의 죽음으로 인해 실의와 슬픔에 빠져 있던 마리아에게"))
        #expect(model.state.message == nil)
        #expect(model.showsCapsule == true)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        let record = try #require(records.first)
        #expect(record.surface == .article)
        #expect(record.cause == .parse(.articlePassageLabel))
        #expect(record.identifier.contains("no=11518"))
        #expect(record.identifier == "no=11518 2020/08/04 요한복음 11:28-44")
        #expect(record.line(calendar: env.calendar).contains("파싱 실패 · 본문 라벨 없음"))
        #expect(record.logLine == "파싱 실패 · 본문 라벨 없음 · no=11518 2020/08/04 요한복음 11:28-44")
    }

    // MARK: AC-7 main row

    // AC-7: main row failure keeps the cause, one .main record "after=2025/09/10", arrows stay hidden
    @Test(arguments: [0, 1, 2, 3])
    func ac7_mainRowCauses(kind: Int) async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let error: any Error
        let cause: FailureCause
        let message: String
        switch kind {
        case 0:
            error = URLError(.notConnectedToInternet); cause = .connection; message = "인터넷 연결을 확인해 주세요"
        case 1:
            error = DevotionLoadError.badStatus(500); cause = .httpStatus(500)
            message = "교회 홈페이지가 응답하지 않아요 (HTTP 500)"
        case 2:
            error = DevotionLoadError.notUTF8; cause = .notUTF8; message = "묵상 목록을 읽지 못했어요"
        default:
            error = F11OtherError(); cause = .unknown(typeName: "F11OtherError"); message = "묵상 목록을 읽지 못했어요"
        }
        let homepage = F11Homepage(search: ["2025/09/11": .failure(error)], defaultSearch: try Self.emptyPage())
        let model = try env.mainModel(homepage: homepage, youtube: try Self.noVideo())
        await model.load()

        #expect(model.oldRow == .networkError(cause))
        #expect(model.oldRow.message == message)
        #expect(MainRowRules.arrows(for: model.oldRow) == NavArrows.none)
        #expect(MainRowRules.arrows(for: .networkError(cause)) == NavArrows.none)
        #expect(model.newRow == .noNextDevotion)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .main)
        #expect(records.first?.cause == cause)
        #expect(records.first?.identifier == "after=2025/09/10")
    }

    // AC-7 boundary: retry of a failed row records again with the same identifier; a successful retry does not
    @Test func ac7_retryRecordsEachFailure() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(search: ["2025/09/11": .failure(DevotionLoadError.badStatus(500))],
                                   defaultSearch: try Self.emptyPage())
        let model = try env.mainModel(homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        await model.retry(.oldTestament)
        #expect(env.failureLog.recent().count == 2)
        #expect(env.failureLog.recent().map(\.identifier) == ["after=2025/09/10", "after=2025/09/10"])

        await homepage.setSearch("2025/09/11", .html(try Self.html("cast-search-proverbs-23")))
        await model.retry(.oldTestament)
        #expect(model.oldRow.message == nil)
        #expect(env.failureLog.recent().count == 2)
    }

    // MARK: AC-8 move

    // AC-8 (a): AdjacentDevotionSearch.move keeps the cause; messages per cause
    @Test func ac8_adjacentSearchCauses() async throws {
        let from = DevotionDate(year: 2025, month: 9, day: 11)
        let offline = F11Homepage(search: ["2025/09/12": .failure(URLError(.notConnectedToInternet))],
                                  defaultSearch: try Self.emptyPage())
        #expect(await AdjacentDevotionSearch.move(.next, from: from, using: offline) == .networkError(.connection))
        let http = F11Homepage(search: ["2025/09/10": .failure(DevotionLoadError.badStatus(500))],
                               defaultSearch: try Self.emptyPage())
        #expect(await AdjacentDevotionSearch.move(.previous, from: from, using: http) == .networkError(.httpStatus(500)))

        for direction in [MoveDirection.previous, .next] {
            #expect(AdjacentDevotionSearch.message(for: .networkError(.httpStatus(500)), direction: direction)
                == "교회 홈페이지가 응답하지 않아요 (HTTP 500)")
            #expect(AdjacentDevotionSearch.message(for: .networkError(.notUTF8), direction: direction)
                == "묵상 목록을 읽지 못했어요")
            #expect(AdjacentDevotionSearch.message(for: .networkError(.unknown(typeName: "X")), direction: direction)
                == "묵상 목록을 읽지 못했어요")
            #expect(AdjacentDevotionSearch.message(for: .networkError(.connection), direction: direction)
                == "인터넷 연결을 확인해 주세요")
        }
        #expect(AdjacentDevotionSearch.message(for: .notFound, direction: .previous) == "이전 묵상을 찾지 못했습니다")
        #expect(AdjacentDevotionSearch.message(for: .notFound, direction: .next) == "다음 묵상을 찾지 못했습니다")
    }

    // AC-8 (b): devotion screen move fails on badStatus 500 → notice, one .move record, screen unchanged
    @Test func ac8_devotionMoveFailure() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(article: [15155: .html(try Self.html("cast-body-15155"))],
                                   defaultSearch: try Self.emptyPage())
        let entry = try Self.oldEntry()
        let model = env.devotionModel(testament: .oldTestament, entry: entry,
                                      homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        let shown = model.state
        try #require(Self.content(shown) != nil)

        await homepage.setSearch("2025/09/12", .failure(DevotionLoadError.badStatus(500)))
        await model.move(.next)

        #expect(model.notice == "교회 홈페이지가 응답하지 않아요 (HTTP 500)")
        #expect(model.state == shown)
        #expect(model.entry == entry)
        #expect(model.isMoving == false)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .move)
        #expect(records.first?.cause == .httpStatus(500))
        #expect(records.first?.identifier == "from=2025/09/11 next")
    }

    // AC-8 (c): main row move fails on badStatus 500 → row notice, one .move record, row unchanged
    @Test func ac8_mainMoveFailure() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(search: ["2025/09/11": .html(try Self.html("cast-search-proverbs-23"))],
                                   defaultSearch: try Self.emptyPage())
        let model = try env.mainModel(homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        let row = model.oldRow
        guard case .ready(let content) = row else {
            Issue.record("old row must be ready, got \(row)")
            return
        }
        try #require(content.entry.date == DevotionDate(year: 2025, month: 9, day: 11))

        await homepage.setSearch("2025/09/12", .failure(DevotionLoadError.badStatus(500)))
        await model.move(.oldTestament, .next)

        #expect(model.notice(for: .oldTestament) == "교회 홈페이지가 응답하지 않아요 (HTTP 500)")
        #expect(model.oldRow == row)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .move)
        #expect(records.first?.cause == .httpStatus(500))
        #expect(records.first?.identifier == "from=2025/09/11 next")
    }

    // AC-8 (d): ‹ on a .noNextDevotion row, the lastSeen search fails with 503 → notice, record "on=<lastSeen>"
    @Test func ac8_revealLastSeenFailure() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(defaultSearch: try Self.emptyPage())
        let model = try env.mainModel(homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        #expect(model.oldRow == .noNextDevotion)
        #expect(env.failureLog.recent().count == 0)

        await homepage.setSearch("2025/09/10", .failure(DevotionLoadError.badStatus(503)))
        await model.navigate(.oldTestament, .previous)

        #expect(model.oldRow == .noNextDevotion)
        #expect(model.notice(for: .oldTestament) == "교회 홈페이지가 응답하지 않아요 (HTTP 503)")
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .move)
        #expect(records.first?.cause == .httpStatus(503))
        #expect(records.first?.identifier == "on=2025/09/10")
    }

    // MARK: AC-9 video

    // AC-9: video search failure keeps the cause in the slot, screen stays .showing, one .video record
    @Test(arguments: [0, 1, 2])
    func ac9_videoFailureCauses(kind: Int) async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let youtube: F11YouTube
        let cause: FailureCause
        let message: String
        switch kind {
        case 0:
            youtube = F11YouTube(.failure(URLError(.notConnectedToInternet))); cause = .connection
            message = "인터넷 연결을 확인해 주세요"
        case 1:
            youtube = F11YouTube(.failure(YouTubeSearchError.badStatus(403))); cause = .httpStatus(403)
            message = "유튜브 검색이 응답하지 않아요 (HTTP 403)"
        default:
            youtube = F11YouTube(.data(Data("not json".utf8))); cause = .parse(.videoResponse)
            message = "영상 검색 결과를 읽지 못했어요"
        }
        let homepage = F11Homepage(article: [11480: .html(try Self.html("cast-body-11480"))],
                                   defaultSearch: try Self.emptyPage())
        let model = env.devotionModel(testament: .newTestament, entry: try Self.newEntry(),
                                      homepage: homepage, youtube: youtube, apiKey: "k")
        await model.load()

        let content = try #require(Self.content(model.state))
        #expect(content.video == .networkError(cause))
        #expect(content.video.message == message)
        #expect(model.state.message == nil)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .video)
        #expect(records.first?.cause == cause)
        #expect(records.first?.identifier == "2020/07/13 요한복음 5:30-47")
    }

    // MARK: AC-10 no API key leak

    private static let secret = "TESTKEY-f11-9z"

    private static func expectNoLeak(_ env: F11Env) throws {
        let raw = try #require(env.defaults.data(forKey: FailureLogStore.key))
        let text = String(decoding: raw, as: UTF8.self)
        let records = env.failureLog.recent()
        let texts = [text] + records.map(\.logLine) + records.map { $0.line(calendar: env.calendar) }
        for t in texts {
            #expect(!t.contains(Self.secret), "\(t)")
            #expect(!t.contains("key="), "\(t)")
            #expect(!t.contains("https://"), "\(t)")
            #expect(!t.contains("googleapis"), "\(t)")
        }
    }

    // AC-10 (FR-4): AC-9 (a)(b)(c) with a real-looking key → the key / URL never reaches the log
    @Test func ac10_apiKeyNotLogged() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let replies: [F11YouTube.Reply] = [
            .failure(URLError(.notConnectedToInternet)),
            .failure(YouTubeSearchError.badStatus(403)),
            .data(Data("not json".utf8)),
        ]
        for reply in replies {
            let homepage = F11Homepage(article: [11480: .html(try Self.html("cast-body-11480"))],
                                       defaultSearch: try Self.emptyPage())
            let youtube = F11YouTube(reply)
            let model = env.devotionModel(testament: .newTestament, entry: try Self.newEntry(),
                                          homepage: homepage, youtube: youtube, apiKey: Self.secret)
            await model.load()
            // the key really was in the request URL, so its absence in the log is meaningful
            let url = try #require(await youtube.requested.first)
            #expect(url.absoluteString.contains(Self.secret))
        }
        #expect(env.failureLog.recent().count == 3)
        try Self.expectNoLeak(env)
    }

    // AC-10 boundary (JUDGE #20): an unknown-cause error whose description contains the key/URL is still not logged
    @Test func ac10_unknownCauseDoesNotLeak() async throws {
        struct LeakyError: Error, CustomStringConvertible {
            var description: String { "failed https://www.googleapis.com/youtube/v3/search?key=TESTKEY-f11-9z" }
        }
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(article: [11480: .html(try Self.html("cast-body-11480"))],
                                   defaultSearch: try Self.emptyPage())
        let model = env.devotionModel(testament: .newTestament, entry: try Self.newEntry(),
                                      homepage: homepage, youtube: F11YouTube(.failure(LeakyError())),
                                      apiKey: Self.secret)
        await model.load()
        let content = try #require(Self.content(model.state))
        #expect(content.video.message == "영상 검색 결과를 읽지 못했어요")
        let record = try #require(env.failureLog.recent().first)
        guard case .unknown = record.cause else {
            Issue.record("expected .unknown, got \(record.cause)")
            return
        }
        try Self.expectNoLeak(env)
    }

    // MARK: AC-12 Bible sheet

    // AC-12: Bible failure → .failed(title:cause:), per-cause message, one .bible record; screen untouched
    @Test(arguments: [0, 1, 2])
    func ac12_bibleFailureCauses(kind: Int) async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let reply: F11Homepage.Reply
        let cause: FailureCause
        let message: String
        switch kind {
        case 0:
            reply = .failure(URLError(.notConnectedToInternet)); cause = .connection
            message = "인터넷 연결을 확인해 주세요"
        case 1:
            reply = .failure(DevotionLoadError.badStatus(500)); cause = .httpStatus(500)
            message = "성경 사이트가 응답하지 않아요 (HTTP 500)"
        default:
            reply = .html("<html></html>"); cause = .parse(.bibleNoVerses)
            message = "성경 본문을 읽지 못했어요"
        }
        let homepage = F11Homepage(article: [15155: .html(try Self.html("cast-body-15155"))],
                                   bible: [23: reply], defaultSearch: try Self.emptyPage())
        let model = env.devotionModel(testament: .oldTestament, entry: try Self.oldEntry(),
                                      homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        let shown = model.state
        try #require(Self.content(shown) != nil)

        await model.openBible()

        #expect(model.bibleSheet == .failed(title: "잠언 23:24-35", cause: cause))
        #expect(model.bibleSheet.message == message)
        #expect(model.state == shown)
        #expect(model.notice == nil)
        #expect(model.feedback == nil)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .bible)
        #expect(records.first?.cause == cause)
        #expect(records.first?.identifier == "pro 23 잠언 23:24-35")
    }

    // AC-12 boundary (§3-3): a failure that arrives after the sheet was closed is dropped from the UI but still recorded
    @Test func ac12_lateFailureStillRecorded() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(article: [15155: .html(try Self.html("cast-body-15155"))],
                                   bible: [23: .failure(DevotionLoadError.badStatus(500))],
                                   defaultSearch: try Self.emptyPage())
        let model = env.devotionModel(testament: .oldTestament, entry: try Self.oldEntry(),
                                      homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        await homepage.closeBibleGate()

        let task = Task { await model.openBible() }
        var parked = 0
        for _ in 0..<10_000 {
            parked = await homepage.parkedCount
            if parked > 0 { break }
            await Task.yield()
        }
        try #require(parked == 1)
        model.closeBible()
        await homepage.openBibleGate()
        await task.value

        #expect(model.bibleSheet == .closed)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .bible)
        #expect(records.first?.cause == .httpStatus(500))
    }

    // MARK: AC-16 non-failures are not recorded

    // AC-16: main .noNextDevotion → no record, message unchanged
    @Test func ac16_noNextDevotionNotRecorded() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let model = try env.mainModel(homepage: F11Homepage(defaultSearch: try Self.emptyPage()),
                                      youtube: try Self.noVideo())
        await model.load()
        #expect(model.oldRow == .noNextDevotion)
        #expect(model.newRow == .noNextDevotion)
        #expect(model.oldRow.message == "다음 묵상을 찾지 못했습니다")
        #expect(env.failureLog.recent() == [])
    }

    // AC-16: move .notFound (both directions) and the ‹ reveal that finds nothing → no record
    @Test func ac16_notFoundMovesNotRecorded() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(article: [15155: .html(try Self.html("cast-body-15155"))],
                                   defaultSearch: try Self.emptyPage())
        let model = env.devotionModel(testament: .oldTestament, entry: try Self.oldEntry(),
                                      homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        await model.move(.next)
        #expect(model.notice == "다음 묵상을 찾지 못했습니다")
        await model.move(.previous)
        #expect(model.notice == "이전 묵상을 찾지 못했습니다")

        let main = try env.mainModel(homepage: F11Homepage(defaultSearch: try Self.emptyPage()),
                                     youtube: try Self.noVideo())
        await main.load()
        await main.navigate(.oldTestament, .previous)
        #expect(main.notice(for: .oldTestament) == "이전 묵상을 찾지 못했습니다")

        #expect(env.failureLog.recent() == [])
    }

    // AC-16: video .notFound (no match, and no API key) → no record, "영상을 찾지 못했습니다"
    @Test(arguments: [true, false])
    func ac16_videoNotFoundNotRecorded(hasKey: Bool) async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(article: [11480: .html(try Self.html("cast-body-11480"))],
                                   defaultSearch: try Self.emptyPage())
        let model = env.devotionModel(testament: .newTestament, entry: try Self.newEntry(),
                                      homepage: homepage, youtube: try Self.noVideo(), apiKey: hasKey ? "k" : nil)
        await model.load()
        let content = try #require(Self.content(model.state))
        #expect(content.video == .notFound)
        #expect(content.video.message == "영상을 찾지 못했습니다")
        #expect(env.failureLog.recent() == [])
    }

    // AC-16: every success path (main rows, article, video found, Bible sheet) → no record
    @Test func ac16_successNotRecorded() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(
            search: [
                "2025/09/11": .html(try Self.html("cast-search-proverbs-23")),
                "2020/07/13": .html(try Self.html("cast-search-john-5")),
            ],
            article: [
                15155: .html(try Self.html("cast-body-15155")),
                11480: .html(try Self.html("cast-body-11480")),
            ],
            bible: [23: .html(try FixtureLoader.html("bskorea-GAE-pro-23"))],
            defaultSearch: try Self.emptyPage())
        let main = try env.mainModel(homepage: homepage, youtube: try Self.noVideo())
        await main.load()
        #expect(main.oldRow.message == nil)
        #expect(main.newRow.message == nil)

        let old = env.devotionModel(testament: .oldTestament, entry: try Self.oldEntry(),
                                    homepage: homepage, youtube: try Self.noVideo())
        await old.load()
        await old.openBible()
        if case .showing = old.bibleSheet {} else { Issue.record("bible sheet must be showing, got \(old.bibleSheet)") }

        let youtube = F11YouTube(.data(try FixtureLoader.data("yt-search-20200713", ext: "json")))
        let new = env.devotionModel(testament: .newTestament, entry: try Self.newEntry(),
                                    homepage: homepage, youtube: youtube, apiKey: "k")
        await new.load()
        #expect(Self.content(new.state)?.video == .video(id: "M5VtIg1WAic"))

        #expect(env.failureLog.recent() == [])
    }
}

// MARK: - F-11b list page read failure (DESIGN §5 AC-111 … AC-118)

/// Pages for the list verdict, built by substitution on existing fixtures (F-11b DESIGN §5).
private enum F11bPages {
    static func emptyPage() throws -> String { try FixtureLoader.html("cast-search-date-20250914") }

    /// 0-entry page, table id renamed → .listTable.
    static func noTable() throws -> String {
        let html = try emptyPage()
        try #require(html.contains("id='mainIndexTable'"))
        return html.replacingOccurrences(of: "id='mainIndexTable'", with: "id='listTable'")
    }

    /// 1-entry page, title date rewritten → .listTitles.
    static func badTitles() throws -> String {
        let html = try FixtureLoader.html("cast-search-date-20250912")
        try #require(html.contains("2025/09/12"))
        return html.replacingOccurrences(of: "2025/09/12", with: "2025.09.12")
    }

    /// proverbs-23 + undated link before the table → parses 6, first #15155.
    static func partial() throws -> String {
        let html = try FixtureLoader.html("cast-search-proverbs-23")
        let tableOpen = "<table id='mainIndexTable'"
        try #require(html.components(separatedBy: tableOpen).count == 2)
        return html.replacingOccurrences(of: tableOpen, with: "<a class=subjectColor> 공지사항</a>" + tableOpen)
    }

    static func broken(_ stage: ParseStage) throws -> String {
        switch stage {
        case .listTable: return try noTable()
        case .listTitles: return try badTitles()
        default:
            Issue.record("no broken page for \(stage.rawValue)")
            return ""
        }
    }

    static func logLine(_ stage: ParseStage, _ identifier: String) -> String {
        let label = stage == .listTable ? "목록 표 없음" : "목록 제목 해석 실패"
        return "파싱 실패 · \(label) · \(identifier)"
    }

    /// `search=` values of the requested URLs, in request order.
    static func searchDates(_ urls: [URL]) -> [String] {
        urls.compactMap { url in
            URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "search" })?.value
        }
    }

    static let unreadable = "묵상 목록을 읽지 못했어요"
}

struct ListReadFailureCauseTests {

    // AC-113: new stage labels
    @Test func ac113_stageLabels() {
        #expect(ParseStage.listTable.label == "목록 표 없음")
        #expect(ParseStage.listTitles.label == "목록 제목 해석 실패")
        #expect(ParseStage.listTable.rawValue == "listTable")
        #expect(ParseStage.listTitles.rawValue == "listTitles")
    }

    // AC-113: cause labels, kind, from(), on-screen text
    @Test func ac113_causeFromStage() {
        #expect(FailureCause.parse(.listTable).label == "파싱 실패 · 목록 표 없음")
        #expect(FailureCause.parse(.listTitles).label == "파싱 실패 · 목록 제목 해석 실패")
        #expect(FailureCause.parse(.listTable).kind == .unreadable)
        #expect(FailureCause.parse(.listTitles).kind == .unreadable)
        #expect(FailureCause.from(ParseStage.listTable) == .parse(.listTable))
        #expect(FailureCause.from(ParseStage.listTitles) == .parse(.listTitles))
        #expect(FailureMessage.text(.unreadable, on: .main) == "묵상 목록을 읽지 못했어요")
        #expect(FailureMessage.text(.unreadable, on: .move) == "묵상 목록을 읽지 못했어요")
    }

    // AC-113 boundary: from() maps every ParseStage to .parse(itself), not only the new ones
    @Test func ac113_fromMapsExistingStagesToo() {
        let stages: [ParseStage] = [.articleBodyDiv, .articlePassageLabel, .bibleNoVerses,
                                    .bibleVerseRange, .videoResponse, .unspecified]
        for stage in stages {
            #expect(FailureCause.from(stage) == .parse(stage), "stage \(stage.rawValue)")
        }
    }

    // AC-113 boundary: a record carrying a new stage round-trips through JSON
    @Test func ac113_recordWithNewStageRoundTrips() throws {
        let record = FailureRecord(date: Date(timeIntervalSince1970: 0), surface: .main,
                                   cause: .parse(.listTitles), identifier: "after=2025/09/10")
        let data = try JSONEncoder().encode([record])
        #expect(try JSONDecoder().decode([FailureRecord].self, from: data) == [record])
        #expect(record.logLine == "파싱 실패 · 목록 제목 해석 실패 · after=2025/09/10")
    }

    // MARK: AC-114 the three searches stop at the broken day

    private static func expectThrows(_ stage: ParseStage, _ body: () async throws -> DevotionEntry?) async {
        do {
            let found = try await body()
            Issue.record("expected \(stage.rawValue) to be thrown, got \(String(describing: found))")
        } catch {
            #expect(error as? ParseStage == stage)
            #expect(FailureCause.from(error) == .parse(stage))
        }
    }

    // AC-114: NextDevotionSearch.findNext stops on the first (broken) day
    @Test(arguments: [ParseStage.listTable, .listTitles])
    func ac114_findNextStops(stage: ParseStage) async throws {
        let homepage = F11Homepage(search: ["2025/09/11": .html(try F11bPages.broken(stage))],
                                   defaultSearch: try F11bPages.emptyPage())
        await Self.expectThrows(stage) {
            try await NextDevotionSearch.findNext(after: DevotionDate(year: 2025, month: 9, day: 10), using: homepage)
        }
        #expect(F11bPages.searchDates(await homepage.requested) == ["2025/09/11"])
    }

    // AC-114 boundary: broken page on day 2 → stops at its first search
    @Test(arguments: [ParseStage.listTable, .listTitles])
    func ac114_findNextStopsOnSecondDay(stage: ParseStage) async throws {
        let homepage = F11Homepage(search: ["2025/09/12": .html(try F11bPages.broken(stage))],
                                   defaultSearch: try F11bPages.emptyPage())
        await Self.expectThrows(stage) {
            try await NextDevotionSearch.findNext(after: DevotionDate(year: 2025, month: 9, day: 10), using: homepage)
        }
        #expect(F11bPages.searchDates(await homepage.requested) == allStyles(["2025/09/11"]) + ["2025/09/12"])
    }

    // AC-114: AdjacentDevotionSearch.findPrevious stops on the broken day
    @Test(arguments: [ParseStage.listTable, .listTitles])
    func ac114_findPreviousStops(stage: ParseStage) async throws {
        let homepage = F11Homepage(search: ["2025/09/11": .html(try F11bPages.broken(stage))],
                                   defaultSearch: try F11bPages.emptyPage())
        await Self.expectThrows(stage) {
            try await AdjacentDevotionSearch.findPrevious(before: DevotionDate(year: 2025, month: 9, day: 12), using: homepage)
        }
        #expect(F11bPages.searchDates(await homepage.requested) == ["2025/09/11"])
    }

    // AC-114: AdjacentDevotionSearch.move → .networkError(.parse(stage)), not .notFound
    @Test(arguments: [ParseStage.listTable, .listTitles])
    func ac114_moveIsNetworkError(stage: ParseStage) async throws {
        let homepage = F11Homepage(search: ["2025/09/12": .html(try F11bPages.broken(stage))],
                                   defaultSearch: try F11bPages.emptyPage())
        let outcome = await AdjacentDevotionSearch.move(.next, from: DevotionDate(year: 2025, month: 9, day: 11),
                                                       using: homepage)
        #expect(outcome == .networkError(.parse(stage)))
        #expect(AdjacentDevotionSearch.message(for: outcome, direction: .next) == F11bPages.unreadable)
        #expect(F11bPages.searchDates(await homepage.requested) == ["2025/09/12"])
    }

    // AC-114: SeenDevotionSearch.find throws instead of returning nil
    @Test(arguments: [ParseStage.listTable, .listTitles])
    func ac114_seenFindThrows(stage: ParseStage) async throws {
        let homepage = F11Homepage(search: ["2025/09/10": .html(try F11bPages.broken(stage))],
                                   defaultSearch: try F11bPages.emptyPage())
        await Self.expectThrows(stage) {
            try await SeenDevotionSearch.find(on: DevotionDate(year: 2025, month: 9, day: 10), using: homepage)
        }
        #expect(F11bPages.searchDates(await homepage.requested) == ["2025/09/10"])
    }
}

@MainActor
struct ListReadFailureModelTests {

    private static func noVideo() throws -> F11YouTube {
        F11YouTube(.data(try FixtureLoader.data("yt-search-20200714", ext: "json")))
    }

    /// Old 2025/09/11 잠언 23:24-35 #15155.
    private static func oldEntry() throws -> DevotionEntry {
        let entries = DevotionListParser.parseEntries(fromHTML: try FixtureLoader.html("cast-search-proverbs-23"))
        let e = try #require(entries.first(where: { $0.date == DevotionDate(year: 2025, month: 9, day: 11) }))
        try #require(e.articleNo == 15155)
        return e
    }

    private static func content(_ state: DevotionScreenState) -> DevotionScreenContent? {
        if case .showing(let c) = state { return c }
        return nil
    }

    // AC-115: main row on a broken list page → read failure, one .main record, no further days
    @Test(arguments: [ParseStage.listTable, .listTitles])
    func ac115_mainRowReadFailure(stage: ParseStage) async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(search: ["2025/09/11": .html(try F11bPages.broken(stage))],
                                   defaultSearch: try F11bPages.emptyPage())
        let model = try env.mainModel(homepage: homepage, youtube: try Self.noVideo())
        await model.load()

        #expect(model.oldRow == .networkError(.parse(stage)))
        #expect(model.oldRow.message == F11bPages.unreadable)
        #expect(MainRowRules.arrows(for: model.oldRow) == NavArrows.none)
        #expect(model.newRow == .noNextDevotion)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .main)
        #expect(records.first?.cause == .parse(stage))
        #expect(records.first?.identifier == "after=2025/09/10")
        #expect(records.first?.logLine == F11bPages.logLine(stage, "after=2025/09/10"))
        let oldDates = F11bPages.searchDates(await homepage.requested).filter { $0.hasPrefix("2025/") }
        #expect(oldDates == ["2025/09/11"])
    }

    // AC-116: main row move onto a broken page → unreadable notice, row unchanged, one .move record
    @Test(arguments: [ParseStage.listTable, .listTitles])
    func ac116_mainMoveReadFailure(stage: ParseStage) async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(search: ["2025/09/11": .html(try FixtureLoader.html("cast-search-proverbs-23"))],
                                   defaultSearch: try F11bPages.emptyPage())
        let model = try env.mainModel(homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        let row = model.oldRow
        guard case .ready(let content) = row else {
            Issue.record("old row must be ready, got \(row)")
            return
        }
        try #require(content.entry.date == DevotionDate(year: 2025, month: 9, day: 11))
        try #require(env.failureLog.recent().isEmpty)

        await homepage.setSearch("2025/09/12", .html(try F11bPages.broken(stage)))
        await model.move(.oldTestament, .next)

        #expect(model.notice(for: .oldTestament) == F11bPages.unreadable)
        #expect(model.oldRow == row)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .move)
        #expect(records.first?.cause == .parse(stage))
        #expect(records.first?.identifier == "from=2025/09/11 next")
    }

    // AC-116: devotion screen move onto a broken page → unreadable notice, screen unchanged, one .move record
    @Test(arguments: [ParseStage.listTable, .listTitles])
    func ac116_devotionMoveReadFailure(stage: ParseStage) async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(article: [15155: .html(try FixtureLoader.html("cast-body-15155"))],
                                   defaultSearch: try F11bPages.emptyPage())
        let entry = try Self.oldEntry()
        let model = env.devotionModel(testament: .oldTestament, entry: entry,
                                      homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        let shown = model.state
        try #require(Self.content(shown) != nil)

        await homepage.setSearch("2025/09/12", .html(try F11bPages.broken(stage)))
        await model.move(.next)

        #expect(model.notice == F11bPages.unreadable)
        #expect(model.state == shown)
        #expect(model.entry == entry)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .move)
        #expect(records.first?.cause == .parse(stage))
        #expect(records.first?.identifier == "from=2025/09/11 next")
    }

    // AC-117: ‹ reveal on a .noNextDevotion row hits a broken page → unreadable notice, one record "on=2025/09/10"
    @Test(arguments: [ParseStage.listTable, .listTitles])
    func ac117_revealLastSeenReadFailure(stage: ParseStage) async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(defaultSearch: try F11bPages.emptyPage())
        let model = try env.mainModel(homepage: homepage, youtube: try Self.noVideo())
        await model.load()
        #expect(model.oldRow == .noNextDevotion)
        #expect(env.failureLog.recent().count == 0)
        let before = await homepage.requested.count

        await homepage.setSearch("2025/09/10", .html(try F11bPages.broken(stage)))
        await model.navigate(.oldTestament, .previous)

        #expect(model.oldRow == .noNextDevotion)
        #expect(model.notice(for: .oldTestament) == F11bPages.unreadable)
        let records = env.failureLog.recent()
        #expect(records.count == 1)
        #expect(records.first?.surface == .move)
        #expect(records.first?.cause == .parse(stage))
        #expect(records.first?.identifier == "on=2025/09/10")
        let sent = Array(await homepage.requested.dropFirst(before))
        #expect(F11bPages.searchDates(sent) == ["2025/09/10"])
    }

    // AC-118: 0-result pages stay "not found" everywhere, no record
    @Test func ac118_emptyPagesStayNotFound() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let main = try env.mainModel(homepage: F11Homepage(defaultSearch: try F11bPages.emptyPage()),
                                     youtube: try Self.noVideo())
        await main.load()
        #expect(main.oldRow == .noNextDevotion)
        #expect(main.newRow == .noNextDevotion)
        #expect(main.oldRow.message == "다음 묵상을 찾지 못했습니다")

        let homepage = F11Homepage(article: [15155: .html(try FixtureLoader.html("cast-body-15155"))],
                                   defaultSearch: try F11bPages.emptyPage())
        let screen = env.devotionModel(testament: .oldTestament, entry: try Self.oldEntry(),
                                       homepage: homepage, youtube: try Self.noVideo())
        await screen.load()
        await screen.move(.next)
        #expect(screen.notice == "다음 묵상을 찾지 못했습니다")
        await screen.move(.previous)
        #expect(screen.notice == "이전 묵상을 찾지 못했습니다")

        await main.navigate(.oldTestament, .previous)
        #expect(main.notice(for: .oldTestament) == "이전 묵상을 찾지 못했습니다")

        #expect(env.failureLog.recent() == [])
    }

    // AC-118: a partly parseable page is used as before (dated entries only), no record
    @Test func ac118_partialPageStillLoads() async throws {
        let env = try F11Env()
        defer { env.cleanup() }
        let homepage = F11Homepage(search: ["2025/09/11": .html(try F11bPages.partial())],
                                   defaultSearch: try F11bPages.emptyPage())
        let model = try env.mainModel(homepage: homepage, youtube: try Self.noVideo())
        await model.load()

        guard case .ready(let content) = model.oldRow else {
            Issue.record("old row must be ready, got \(model.oldRow)")
            return
        }
        #expect(content.entry.date == DevotionDate(year: 2025, month: 9, day: 11))
        #expect(content.entry.articleNo == 15155)
        #expect(env.failureLog.recent() == [])
    }
}
