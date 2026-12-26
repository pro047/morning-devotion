//
//  ReadEveryPostTests.swift
//  MorningDevotionTests
//
//  F-13: every post is found in date order, opens, and shows every verse.
//  Shared offline fakes live in OfflineCacheTests.swift.
//

import Foundation
import Testing
@testable import MorningDevotion

/// Fake homepage that searches like the real one: partial title match, newest first, 9 results per page.
/// Any article number answers with `articleHTML`; any bible chapter answers with verses 1-60.
private actor FakeBoard: DevotionHTMLFetching {
    private let posts: [(title: String, no: Int)]
    private let articleHTML: String
    private var failures: [String: any Error] = [:]
    private(set) var requested: [String] = []

    /// `titles` newest first, like the board. Numbers go down from 900.
    init(_ titles: [String], articleHTML: String = "") {
        posts = titles.enumerated().map { ($0.element, 900 - $0.offset) }
        self.articleHTML = articleHTML
    }

    func fail(_ key: String, _ error: any Error) { failures[key] = error }

    func fetchHTML(from url: URL) async throws -> String {
        let key = OfflineNetwork.describe(url)
        requested.append(key)
        if let error = failures[key] { throw error }
        if key.hasPrefix("no=") { return articleHTML }
        if key.hasPrefix("bible=") {
            return (1...60).map { "<span class=\"number\">\($0)&nbsp;</span>v\($0)<br>" }.joined()
        }
        let term = String(key.dropFirst("search=".count))
        let rows = posts.filter { $0.title.contains(term) }.prefix(9).map {
            "<tr><td><a href=\"board.php?board=cast&amp;no=\($0.no)\" class=\"subjectColor\">\($0.title)</a></td></tr>"
        }
        return "<table id=\"mainIndexTable\">\(rows.joined())</table>"
    }
}

/// Serves the captured search pages by search term; other terms → the captured 0-result page.
private actor FixtureSearch: DevotionHTMLFetching {
    private let pages: [String: String]
    private(set) var requested: [String] = []

    init(_ fixtures: [String: String]) throws {
        pages = try fixtures.mapValues { try FixtureLoader.html("cast-search-subject-\($0)") }
    }

    func fetchHTML(from url: URL) async throws -> String {
        let term = String(OfflineNetwork.describe(url).dropFirst("search=".count))
        requested.append(term)
        return try pages[term] ?? FixtureLoader.html("cast-search-subject-2025-12-09")
    }
}

@MainActor
struct ReadEveryPostTests {

    private static func date(_ text: String) throws -> DevotionDate {
        try #require(DevotionDate(storageString: text))
    }

    private static let december = [
        "2026/12/19(토) “에스겔 38:1-13” / 작성: 정인철", "2026/12/18(금) “에스겔 37:15-28” / 작성: 김현욱",
        "2026/12/17(목) “에스겔 37:1-14” / 작성: 김광욱", "2026/12/16(수) “에스겔 36:32-38” / 작성: 정민성",
        "2026/12/15(화) “에스겔 36:22-31” / 작성: 김완영", "2026/12/14 (월) “에스겔 36:13-21” / 작성: 이주영",
        "2026/12/12(토) “에스겔 36:1-12” / 작성: 조광묵", "2026/12/11(금) “에스겔 35:1-15” / 작성: 윤지은",
        "2026/12/10(목) “에스겔 34:20-31” / 작성: 이영란",
        "2026/12/4(금) “에스겔 33:1-9” / 작성: 이태선", "2026/12/3(목) “에스겔 32:24-32” / 작성: 강요섭",
        "2026/12/2(수) “에스겔 32:11-23” / 작성: 최정운", "2026/12/1(화) “에스겔 32:1-10” / 작성: 성포해",
        "2026/11/30(월) “에스겔 31:1-18” / 작성: 홍길동",
    ]
    private static let decemberDates = ["2026/11/30", "2026/12/01", "2026/12/02", "2026/12/03", "2026/12/04"]

    private static let holyWeek2026 = [
        "2026/04/06(월) “창세기 46:1-27” / 작성: 홍길동",
        "[ 고난주간 새벽기도회 | 2026.4.4(토) ] 창세기 45:1-15 | 인도 황성..",
        "[ 고난주간 새벽기도회 | 2026.4.3(금) ] 창세기 41:1-25 | 인도 윤지..",
        "[ 고난주간 새벽기도회 | 2026.4.2(목) ] 창세기 40:1-15 | 인도 정한..",
        "[ 고난주간 새벽기도회 | 2026.4.1(수) ] 창세기 39:1-6 | 인도 정한조..",
        "[ 고난주간 새벽기도회 | 2026.3.31(화) ] 창세기 37:12-24 | 인도 정한..",
        "[ 고난주간 새벽기도회 | 2026.3.30(월) ] 창세기37:1-11 | 인도 정한..",
        "2026/03/28(토) “창세기 36:1-43” / 작성: 홍길동",
    ]
    private static let holyWeek2026Dates = [
        "2026/03/28", "2026/03/30", "2026/03/31", "2026/04/01", "2026/04/02", "2026/04/03", "2026/04/04", "2026/04/06",
    ]

    private static let holyWeek2025 = [
        "2025/04/21(월) “잠언 1:1-7” / 작성: 홍길동",
        "[ 고난주간 특새 | 2025.4.19(토) ] 빌립보서 4:1-23 \"그리스도 예수 ..",
        "[고난주간 특새 | 2025.4.18(금) ] 빌립보서 3:1-16 \"주 안에서 기뻐하..",
        "[ 고난주간 특새 | 2025.4.17(목) ] 빌립보서 2:12-30 \"자기 목숨을 돌..",
        "[ 고난주간 특새 | 2025.4.16(수) ] 빌립보서 2:1-18 \"너희 구원을 이..",
        "[ 고난주간 특새 | 2025.4.15(화) ] 빌립보서 1:12-30 \"그리스도가 존..",
        "[ 고난주간 특새 | 2025.4.14(월) ] 빌립보서 1:1-11 \"시작하신 이가.....",
        "2025/04/12(토) “시편 1:1-6” / 작성: 홍길동",
    ]
    private static let holyWeek2025Dates = [
        "2025/04/12", "2025/04/14", "2025/04/15", "2025/04/16", "2025/04/17", "2025/04/18", "2025/04/19", "2025/04/21",
    ]

    private static func expectChain(_ titles: [String], _ dates: [String],
                                    sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let board = FakeBoard(titles)
        for (from, to) in zip(dates, dates.dropFirst()) {
            let next = await AdjacentDevotionSearch.move(.next, from: try date(from), using: board)
            guard case .moved(let entry) = next else {
                Issue.record("next of \(from): \(next)", sourceLocation: sourceLocation)
                continue
            }
            #expect(entry.date.description == to, sourceLocation: sourceLocation)
            let back = await AdjacentDevotionSearch.move(.previous, from: try date(to), using: board)
            guard case .moved(let earlier) = back else {
                Issue.record("previous of \(to): \(back)", sourceLocation: sourceLocation)
                continue
            }
            #expect(earlier.date.description == from, sourceLocation: sourceLocation)
        }
    }

    // MARK: - FR-1 / FR-2 search terms

    @Test(arguments: [
        ("2026/12/04", ["2026/12/04", "2026/12/4(", "2026.12.4("]),
        ("2023/02/04", ["2023/02/04", "2023/2/4(", "2023/02/4(", "2023.2.4("]),
        ("2026/03/30", ["2026/03/30", "2026/3/30(", "2026.3.30("]),
        ("2026/12/24", ["2026/12/24", "2026.12.24("]),
    ])
    func fr1_termsPerDay(day: String, terms: [String]) throws {
        let queries = DevotionSearchQuery.all(for: try Self.date(day))
        #expect(queries.map(\.term) == terms)
        for query in queries {
            #expect(DevotionSearchQuery(term: query.term) == query)
            let url = try #require(DevotionSearchURL.url(query))
            #expect(OfflineNetwork.describe(url) == "search=\(query.term)")
        }
    }

    @Test(arguments: ["", "(", "2026/12/4", "2026/12/04(", "2026/13/4(", "2026/12/32(", "2026.12/4(", "2026.12.04(", "a/b/c(", "2026/12("])
    func fr1_unknownTermsAreNil(term: String) {
        #expect(DevotionSearchQuery(term: term) == nil)
    }

    // FR-2: a hit stops the remaining styles of that day
    @Test func fr2_hitStopsOtherStyles() async throws {
        let board = FakeBoard(Self.december)
        _ = try await NextDevotionSearch.findNext(after: try Self.date("2026/12/11"), using: board)
        #expect(await board.requested == ["search=2026/12/12"])

        let bare = FakeBoard(Self.december)
        _ = try await NextDevotionSearch.findNext(after: try Self.date("2026/12/03"), using: bare)
        #expect(await bare.requested == ["search=2026/12/04", "search=2026/12/4("])
    }

    // MARK: - US-1

    @Test func us1_20251209FromCapturedPages() async throws {
        let site = try FixtureSearch(["2025/12/9(": "2025-12-9_paren"])
        let entry = try #require(try await NextDevotionSearch.findNext(after: try Self.date("2025/12/08"), using: site))
        #expect(entry.date == (try Self.date("2025/12/09")))
        #expect(entry.passageText == "이사야 7:10-25")
    }

    @Test func us1_onlyDayWithoutZeroFromCapturedPages() async throws {
        let site = try FixtureSearch(["2023/02/4(": "2023-02-4_paren"])
        let entry = try #require(try await NextDevotionSearch.findNext(after: try Self.date("2023/02/03"), using: site))
        #expect(entry.date == (try Self.date("2023/02/04")))
        #expect(entry.passageText == "신명기 28:36-57")
    }

    @Test func us1_decemberFromCapturedPages() async throws {
        let site = try FixtureSearch(Dictionary(uniqueKeysWithValues: (1...4).map { ("2026/12/\($0)(", "2026-12-\($0)_paren") }))
        var day = try Self.date("2026/11/30")
        var seen: [String] = []
        for _ in 0..<4 {
            let entry = try #require(try await NextDevotionSearch.findNext(after: day, using: site))
            seen.append(entry.displayTitle)
            day = entry.date
        }
        #expect(seen == ["2026/12/01(화) 에스겔 32:1-10", "2026/12/02(수) 에스겔 32:11-23",
                         "2026/12/03(목) 에스겔 32:24-32", "2026/12/04(금) 에스겔 33:1-9"])
    }

    // Both directions, on a board where "2026/12/1" alone would return 12/19 … 12/10
    @Test func us1_chainBothWays() async throws {
        try await Self.expectChain(Self.december, Self.decemberDates)
    }

    // FR-3: a page mixed with later (or, going back, earlier) days never jumps over the days in between
    @Test func fr3_mixedPageDoesNotSkip() async throws {
        let noisy = try FixtureSearch(["2026/12/01": "2026-12-1", "2026/12/2(": "2026-12-2_paren"])
        let next = try await NextDevotionSearch.findNext(after: try Self.date("2026/11/30"), using: noisy)
        #expect(next?.date == (try Self.date("2026/12/02")))

        let back = try FixtureSearch(["2026/12/25": "2026-12-2", "2026/12/24": "2026-12-2"])
        let previous = try await AdjacentDevotionSearch.findPrevious(before: try Self.date("2026/12/26"), using: back)
        #expect(previous?.date == (try Self.date("2026/12/24")))
        #expect(await back.requested.contains("2026/12/24"))
    }

    // Edge policy: an error in a later style is an error, not "no post that day"
    @Test func edge_errorInLaterStyleStops() async throws {
        let board = FakeBoard(Self.december)
        await board.fail("search=2026/12/1(", URLError(.timedOut))
        let outcome = await AdjacentDevotionSearch.move(.next, from: try Self.date("2026/11/30"), using: board)
        #expect(outcome == .networkError(.connection))
        #expect(await board.requested == ["search=2026/12/01", "search=2026/12/1("])
    }

    // "Previous" from a row without a next post shows the last read post, whatever its title style
    @Test(arguments: ["2026/12/04", "2026/03/30"])
    func seenSearchFindsEveryStyle(day: String) async throws {
        let found = try await SeenDevotionSearch.find(on: try Self.date(day), using: FakeBoard(Self.december + Self.holyWeek2026))
        #expect(found?.date.description == day)
    }

    // MARK: - US-2

    @Test func us2_holyWeek2026Chain() async throws {
        try await Self.expectChain(Self.holyWeek2026, Self.holyWeek2026Dates)
    }

    @Test func us2_holyWeek2025Chain() async throws {
        try await Self.expectChain(Self.holyWeek2025, Self.holyWeek2025Dates)
    }

    @Test(arguments: [
        ("2026.3.30", "2026/03/30(월) 창세기 37:1-11"), ("2026.3.31", "2026/03/31(화) 창세기 37:12-24"),
        ("2026.4.1", "2026/04/01(수) 창세기 39:1-6"), ("2026.4.2", "2026/04/02(목) 창세기 40:1-15"),
        ("2026.4.3", "2026/04/03(금) 창세기 41:1-25"), ("2026.4.4", "2026/04/04(토) 창세기 45:1-15"),
        ("2025.4.14", "2025/04/14(월) 빌립보서 1:1-11"), ("2025.4.15", "2025/04/15(화) 빌립보서 1:12-30"),
        ("2025.4.16", "2025/04/16(수) 빌립보서 2:1-18"), ("2025.4.17", "2025/04/17(목) 빌립보서 2:12-30"),
        ("2025.4.18", "2025/04/18(금) 빌립보서 3:1-16"), ("2025.4.19", "2025/04/19(토) 빌립보서 4:1-23"),
    ])
    func us2_titlesFromCapturedPages(page: String, shown: String) throws {
        let html = try FixtureLoader.html("cast-search-subject-\(page)")
        let entries = try DevotionListParser.parsePage(fromHTML: html).get()
        try #require(entries.count == 1)
        #expect(entries[0].displayTitle == shown)
        #expect(MainRowContent(testament: .oldTestament, entry: entries[0], isRead: false).title == shown)
        #expect(entries[0].passage != nil)
        #expect(entries[0].articleNo != nil)
    }

    @Test func us2_gluedPassage() throws {
        let entry = try #require(DevotionTitleParser.parse("2024/01/02(화) “예레미야25:30-38” / 작성: 홍길동"))
        #expect(entry.passageText == "예레미야 25:30-38")
        #expect(entry.passage == Passage(book: "예레미야", chapter: 25, startVerse: 30, endChapter: 25, endVerse: 38))
        #expect(entry.author == "홍길동")
    }

    @Test(arguments: ["[ 공지 ] 안내", "[ 고난주간 | 2026.13.1(월) ] 창세기 1:1-2", "[ 고난주간 | 2026.3.30(월) 창세기 1:1-2"])
    func us2_brokenBracketsAreNil(title: String) {
        #expect(DevotionTitleParser.parse(title) == nil)
    }

    private static func youtube(_ videos: [(id: String, title: String)]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "items": videos.map { ["id": ["videoId": $0.id], "snippet": ["title": $0.title]] as [String: Any] },
        ])
    }

    @Test(arguments: [
        ("[ 고난주간 새벽기도회 | 2026.3.30(월) ] 창세기37:1-11 | 인도 정한..",
         "[ 설교 | 고난주간 새벽기도회 | 2026.3.30(월) ] 창세기 37:1-11  | 인도 정한조"),
        ("[ 고난주간 특새 | 2025.4.14(월) ] 빌립보서 1:1-11 \"시작하신 이가.....",
         "[ 설교 | 고난주간 특별새벽기도회 | 2025.4.14(월) ] 빌립보서 1:1-11 \"시작하신 이가... 이루실 줄\" | 인도 정한조"),
    ])
    func us2_findsSermonVideo(post: String, video: String) async throws {
        let entry = try #require(DevotionTitleParser.parse(post))
        let live = video.replacingOccurrences(of: "[ 설교", with: "[ 생방송")
        let otherDay = video.replacingOccurrences(of: "(월)", with: "").replacingOccurrences(of: "2026.3.30", with: "2026.3.31")
            .replacingOccurrences(of: "2025.4.14", with: "2025.4.15")
        let both = try Self.youtube([("live", live), ("other", otherDay), ("sermon", video)])
        #expect(await DevotionVideoFinder.findVideo(for: entry, apiKey: "k", using: OfflineYouTube(.reply(both)))
            == .found(videoID: "sermon"))
        let liveOnly = try Self.youtube([("live", live), ("live2", "생방송 " + video)])
        #expect(await DevotionVideoFinder.findVideo(for: entry, apiKey: "k", using: OfflineYouTube(.reply(liveOnly)))
            == .notFound)
    }

    // Row → screen → bible sheet → "다 봤어요" → next row, for a glued holy-week title
    @Test func us2_readAndFinish() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        env.progress.markSeen(.oldTestament, date: try Self.date("2026/03/28"))
        let board = FakeBoard(Self.holyWeek2026, articleHTML: try FixtureLoader.html("cast-body-15155"))
        let row = await MainRowLoader.load(.oldTestament, lastSeen: try Self.date("2026/03/28"), using: board)
        guard case .ready(let content) = row else { Issue.record("row \(row)"); return }
        #expect(content.title == "2026/03/30(월) 창세기 37:1-11")

        let screen = DevotionScreenModel(testament: .oldTestament, entry: content.entry, store: env.progress,
                                         fetcher: board, searcher: OfflineYouTube(.fail), apiKey: nil)
        await screen.load()
        guard case .showing(let shown) = screen.state else { Issue.record("state \(screen.state)"); return }
        #expect(shown.headerTitle == "2026/03/30(월) 창세기 37:1-11")
        #expect(screen.showsBibleButton)
        await screen.openBible()
        guard case .showing(let text) = screen.bibleSheet else { Issue.record("bible \(screen.bibleSheet)"); return }
        #expect(await board.requested.last == "bible=gen-37")
        #expect(text.sections.first?.verses.map(\.number) == Array(1...11))
        screen.closeBible()
        screen.requestFinish()
        screen.confirmFinish()
        #expect(env.progress.storedProgress().lastSeenOld == (try Self.date("2026/03/30")))
    }

    // MARK: - US-3

    private static func article(_ fixture: String) throws -> DevotionArticle {
        try DevotionArticleParser.parseResult(html: try FixtureLoader.html(fixture)).get()
    }

    @Test func us3_wholeBodyIsShown() throws {
        let a16000 = try Self.article("cast-body-16000")
        #expect(a16000.isMissingPassageLabel)
        #expect(a16000.hymn == nil)
        #expect(a16000.sermon.hasPrefix("찬송가 430장 ‘주와 같이 길가는 것’\n말씀 에스겔 46:1-12\n\n에스겔서는 대체로"))

        let a12115 = try Self.article("cast-body-12115")
        #expect(a12115.isMissingPassageLabel)
        #expect(a12115.sermon.hasPrefix("디도서 1장의 앞부분에서 바울은"))

        let a14150 = try Self.article("cast-body-14150")
        #expect(a14150.isMissingPassageLabel)
        #expect(a14150.sermon.hasPrefix("■ 2024 고난주간 특별새벽기도회 '창문을 열고' | 2일차\n"))
        #expect(a14150.sermon.contains("\n본문 : 요한복음 18:15-27\n15 시몬 베드로와"))
        for a in [a16000, a12115, a14150] {
            #expect(!a.sermon.contains("__CF$cv$params"))
            #expect(!a.sermon.contains("<"))
        }
    }

    @Test func us3_styleAndScriptAreHidden() throws {
        let a = try Self.article("cast-body-11975")
        #expect(a.sermon.hasPrefix("제목 : “고난주간 특별새벽기도회 (인도: 정한조)”"))
        #expect(a.sermon.contains("성경 : 룻기 1:1~5"))
        for hidden in ["downlink", "background", "font-family", "__CF$cv$params", "createElement"] {
            #expect(!a.sermon.contains(hidden), "\(hidden)")
        }
    }

    // A labelled post hides them too
    @Test func us3_styleInsideLabelledPostIsHidden() throws {
        let html = "<div style='margin:60px;'><span>본문</span> 잠언 1:1-7<br />가<STYLE>.a{color:red}</STYLE>나<script>x()</script><br />다</div>"
        #expect(try DevotionArticleParser.parseResult(html: html).get().sermon == "가나\n다")
    }

    private static func screen(_ env: OfflineEnv, _ fixture: String, no: Int, spy: OfflineFailureSpy) throws -> DevotionScreenModel {
        let title = "2022/04/11(월) “에베소서 6:10-17” / 작성: 홍길동"
        var entry = try #require(DevotionTitleParser.parse(title))
        entry.articleNo = no
        return DevotionScreenModel(testament: .newTestament, entry: entry, store: env.progress,
                                   fetcher: FakeBoard([title.replacingOccurrences(of: "04/11", with: "04/12"), title,
                                                       title.replacingOccurrences(of: "04/11", with: "04/09")],
                                                      articleHTML: try FixtureLoader.html(fixture)),
                                   searcher: OfflineYouTube(.reply(OfflineFixture.youtubeJSON(id: "v", title: "2022/04/11(월) “에베소서 6:10-17”"))),
                                   apiKey: "k", failureLog: spy)
    }

    // The record is left when the post is opened, by load and by move
    @Test func us3_missingLabelIsRecorded() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let spy = OfflineFailureSpy()
        let screen = try Self.screen(env, "cast-body-16000", no: 16000, spy: spy)
        await screen.load()
        #expect(spy.items == [.init(surface: .article, cause: .parse(.articlePassageLabel),
                                    identifier: "no=16000 2022/04/11 에베소서 6:10-17")])
        await screen.move(.next)
        #expect(screen.entry.date == (try Self.date("2022/04/12")))
        #expect(spy.items.count == 2)
        #expect(spy.items.last?.identifier == "no=900 2022/04/12 에베소서 6:10-17")
    }

    @Test func us3_labelledPostIsNotRecorded() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let spy = OfflineFailureSpy()
        let screen = try Self.screen(env, "cast-body-15155", no: 15155, spy: spy)
        await screen.load()
        #expect(screen.showsCapsule)
        #expect(spy.items.isEmpty)
    }

    // 12727 is a video only: a sentence in place of the text, everything else as usual
    @Test func us3_emptyBody() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        env.progress.markSeen(.newTestament, date: try Self.date("2022/04/09"))
        let screen = try Self.screen(env, "cast-body-12727", no: 12727, spy: OfflineFailureSpy())
        await screen.load()
        guard case .showing(let content) = screen.state else { Issue.record("state \(screen.state)"); return }
        #expect(content.article.sermon.isEmpty)
        #expect(content.bodyText == "이 묵상에는 글이 없어요")
        #expect(content.video == .video(id: "v"))
        #expect(screen.showsBibleButton)
        #expect(screen.showsCapsule)
        #expect(screen.capsuleCenter == .finish)
        await screen.move(.previous)
        #expect(screen.entry.date == (try Self.date("2022/04/09")))
        await screen.move(.next)
        #expect(screen.entry.date == (try Self.date("2022/04/11")))
        screen.requestFinish()
        screen.confirmFinish()
        #expect(env.progress.storedProgress().lastSeenNew == (try Self.date("2022/04/11")))
    }

    @Test func us3_textIsShownAsIs() throws {
        let entry = try #require(DevotionTitleParser.parse("2025/09/11(목) “잠언 23:24-35”"))
        let article = try Self.article("cast-body-15155")
        let content = DevotionScreenContent(testament: .oldTestament, entry: entry, article: article, video: .notFound)
        #expect(content.bodyText == article.sermon)
        #expect(!article.isMissingPassageLabel)
    }

    @Test func us3_shortHymnLabel() throws {
        let a = try Self.article("cast-body-16004")
        #expect(!a.isMissingPassageLabel)
        #expect(a.passageText == "에스겔 36:13-21")
        #expect(a.hymn == "310장 ‘아 하나님의 은혜로’")
        #expect(a.sermon.hasPrefix("에스겔 36장은 이스라엘의 땅과"))
        #expect(!a.sermon.contains("310장"))
    }

    @Test func us3_plainShortHymnLabel() throws {
        let html = "<div style='margin:60px;'>본문 잠언 1:1-7<br />찬송 : 310장<br />가</div>"
        let a = try DevotionArticleParser.parseResult(html: html).get()
        #expect(a.hymn == "310장")
        #expect(a.sermon == "가")
    }

    @Test(arguments: [
        ("찬송은 1절부터 부릅니다<br />가", "찬송은 1절부터 부릅니다\n가"),
        ("<span>찬송</span>하는 삶<br />가", "찬송하는 삶\n가"),
        ("가<br /><span>찬송</span> 310장을 부릅시다<br />나", "가\n찬송 310장을 부릅시다\n나"),
        ("가<br />찬송 310장<br />나", "가\n찬송 310장\n나"),
    ])
    func us3_hymnWordInSermonIsText(body: String, sermon: String) throws {
        let html = "<div style='margin:60px;'><span>본문</span> 잠언 1:1-7<br />\(body)</div>"
        let a = try DevotionArticleParser.parseResult(html: html).get()
        #expect(a.hymn == nil)
        #expect(a.sermon == sermon)
    }

    @Test func us3_noBodyAreaStillFails() async throws {
        #expect(DevotionArticleParser.parseResult(html: "<p>본문</p>") == .failure(.articleBodyDiv))
    }

    // MARK: - US-4

    private static func verses(_ fixture: String, _ title: String) throws -> [BibleVerse] {
        let passage = try #require(DevotionTitleParser.parse("2026/01/01(목) \(title)")?.passage)
        let page = BibleChapterParser.parse(html: try FixtureLoader.html("bskorea-GAE-\(fixture)"))
        return try #require(BiblePassageSlicer.slice(passage, chapters: [passage.chapter: page])).flatMap(\.verses)
    }

    @Test func us4_groupInTheMiddle() throws {
        let verses = try Self.verses("ezk-24", "에스겔 24:1-14")
        #expect(verses.map(\.label) == ["1", "2", "3", "4-5", "6", "7", "8", "9", "10", "11", "12", "13", "14"])
        #expect(verses[3].text.hasPrefix("건 후에 물을 붓고 양 떼에서 한 마리를 골라"))
    }

    @Test(arguments: [
        ("psa-92", "시편 92:1-15", "1-3", "15"), ("deu-30", "신명기 30:1-10", "1", "9-10"), ("rom-9", "로마서 9:1-18", "1-2", "18"),
    ])
    func us4_groupAtTheEdge(fixture: String, title: String, first: String, last: String) throws {
        let verses = try Self.verses(fixture, title)
        // Every verse of the range is covered, with no gap.
        for (a, b) in zip(verses, verses.dropFirst()) { #expect(b.number == a.endNumber + 1) }
        #expect(verses.last?.label == last)
        #expect(verses.first?.label == first)
    }

    @Test func us4_rangeCutsAGroup() throws {
        #expect(try Self.verses("ezk-24", "에스겔 24:5-7").map(\.label) == ["4-5", "6", "7"])
        #expect(try Self.verses("ezk-24", "에스겔 24:2-4").map(\.label) == ["2", "3", "4-5"])
    }

    // Revelation 22:16-22: the chapter ends at 21, still an error (PRD 6)
    @Test func us4_rangePastTheChapterStillFails() {
        let page = (1...19).map { BibleVerse(number: $0, text: "v") } + [BibleVerse(number: 20, endNumber: 21, text: "v")]
        let passage = Passage(book: "요한계시록", chapter: 22, startVerse: 16, endChapter: 22, endVerse: 22)
        #expect(BiblePassageSlicer.slice(passage, chapters: [22: page]) == nil)
    }

    // MARK: - FR-4 / FR-6 offline

    @Test func offline_keysPerStyle() throws {
        let day = try Self.date("2023/02/04")
        let keys = DevotionSearchQuery.all(for: day).map { OfflineCacheKey.search($0.date, $0.style) }
        #expect(keys.map(\.fileName) == ["search-2023-02-04.html", "search-2023-02-04-bare.html",
                                         "search-2023-02-04-bareDay.html", "search-2023-02-04-dotted.html"])
        for (key, query) in zip(keys, DevotionSearchQuery.all(for: day)) {
            #expect(OfflineCacheKey(fileName: key.fileName) == key)
            #expect(OfflineCacheKey(url: try #require(DevotionSearchURL.url(query))) == key)
        }
        #expect(OfflineCacheKey(fileName: "search-2023-02-04-other.html") == nil)
        #expect(OfflineCacheKey(fileName: "search-2023-02-04-padded.html") == nil)
    }

    // A 0-result page stored by the previous version does not hide the post
    @Test(arguments: [("2026/12/03", "2026/12/04"), ("2026/03/28", "2026/03/30")])
    func offline_oldEmptyPageDoesNotHide(from: String, to: String) async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        env.store.upsert(OfflineRecord(date: "2026/12/12", articleNo: 1, searchDates: [to], chapters: []), for: .oldTestament)
        #expect(try env.store.save(OfflineFixture.emptySearchPage, for: .search(try Self.date(to))))
        let board = FakeBoard(Self.december + Self.holyWeek2026)
        let entry = try await NextDevotionSearch.findNext(
            after: try Self.date(from), using: CachedHTMLFetcher(store: env.store, network: board))
        #expect(entry?.date.description == to)
        #expect(await board.requested.contains("search=\(to)") == false)
    }

    // Prefetch finds the same posts; label-less articles count as complete; all of it reads back offline
    @Test func offline_prefetchThenReadHolyWeek() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        env.progress.markSeen(.oldTestament, date: try Self.date("2026/03/28"))
        env.progress.markSeen(.newTestament, date: try Self.date("2026/11/30"))
        let spy = OfflineFailureSpy()
        let board = FakeBoard(Self.december + Self.holyWeek2026, articleHTML: try FixtureLoader.html("cast-body-14150"))
        await env.prefetcher(board, failureLog: spy).prefetch(progressStore: env.progress)

        #expect(env.dates(.oldTestament) == Array(Self.holyWeek2026Dates.dropFirst()))
        #expect(env.dates(.newTestament).prefix(4) == Self.decemberDates.dropFirst())
        for record in env.store.manifest().old + env.store.manifest().new { #expect(env.store.isComplete(record), "\(record.date)") }
        #expect(spy.items.isEmpty)
        #expect(env.invariantHolds())

        let offline = try OfflineNetwork.standard(old: [], new: [])
        await offline.setOffline(true)
        let cached = CachedHTMLFetcher(store: env.store, network: offline)
        var day = try Self.date("2026/03/28")
        for expected in Self.holyWeek2026Dates.dropFirst() {
            let entry = try #require(try await NextDevotionSearch.findNext(after: day, using: cached))
            #expect(entry.date.description == expected)
            #expect(try await DevotionArticleLoader.load(entry: entry, using: cached).isMissingPassageLabel)
            day = entry.date
        }
        #expect(await offline.requested.isEmpty)
    }
}
