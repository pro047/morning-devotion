//
//  OfflineCacheTests.swift
//  MorningDevotionTests
//
//  F-12 offline cache: keys, usable check, store, read-only cached fetcher, pruning.
//  Also holds the shared F-12 test support (synthetic devotions, fake network/YouTube, temp store)
//  used by OfflinePrefetcherTests and OfflineReadingFlowTests.
//

import Foundation
import Testing
@testable import MorningDevotion

// MARK: - Shared F-12 test support

nonisolated enum OfflineFixture {
    static let emptySearchPage = #"<html><body><table id="mainIndexTable"></table></body></html>"#

    static func html(_ name: String) throws -> String { try FixtureLoader.html(name) }

    /// Article page served for every synthetic article number.
    static func articleHTML() throws -> String { try html("cast-body-15155") }

    /// Chapter pages by "code-chapter".
    static func biblePages() throws -> [String: String] {
        ["pro-23": try html("bskorea-GAE-pro-23"), "jhn-5": try html("bskorea-GAE-jhn-5")]
    }

    /// Date-search page with a single list link (probe/synthetic-list.swift shape).
    static func searchPage(title: String, no: Int) -> String {
        """
        <html><body><table id="mainIndexTable"><tr><td>
        <a href="board.php?board=cast&amp;command=body&amp;no=\(no)" class="subjectColor">\(title)</a>
        </td></tr></table></body></html>
        """
    }

    static func date(_ y: Int, _ m: Int, _ d: Int) -> DevotionDate {
        DevotionDate(year: y, month: m, day: d)
    }

    private static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    static func adding(_ days: Int, to date: DevotionDate) -> DevotionDate {
        let start = utc.date(from: DateComponents(year: date.year, month: date.month, day: date.day))!
        let d = utc.date(byAdding: .day, value: days, to: start)!
        let c = utc.dateComponents([.year, .month, .day], from: d)
        return DevotionDate(year: c.year!, month: c.month!, day: c.day!)
    }

    static func weekday(_ date: DevotionDate) -> String {
        let d = utc.date(from: DateComponents(year: date.year, month: date.month, day: date.day))!
        return ["일", "월", "화", "수", "목", "금", "토"][utc.component(.weekday, from: d) - 1]
    }

    /// One YouTube search.list response whose only item is `title` with `id`.
    static func youtubeJSON(id: String, title: String) -> Data {
        Data(#"{"items":[{"id":{"videoId":"\#(id)"},"snippet":{"title":"\#(title) / 이름"}}]}"#.utf8)
    }
}

/// One synthetic devotion: its date-search page, article number and the chapter it needs.
nonisolated struct OfflineDevotion: Sendable {
    let date: DevotionDate
    let title: String
    let articleNo: Int
    /// "pro-23"; nil when the book has no code.
    let chapterName: String?

    var searchPage: String { OfflineFixture.searchPage(title: title, no: articleNo) }

    /// The entry the app parses from `searchPage` (what the main row / screen model holds).
    func entry() throws -> DevotionEntry {
        let entries = try DevotionListParser.parsePage(fromHTML: searchPage).get()
        return try #require(entries.first)
    }

    var searchKey: OfflineCacheKey { .search(date) }
    var articleKey: OfflineCacheKey { .article(articleNo) }
    var bibleKey: OfflineCacheKey? {
        guard let name = chapterName, let dash = name.lastIndex(of: "-"),
              let chapter = Int(name[name.index(after: dash)...]) else { return nil }
        return .bible(code: String(name[..<dash]), chapter: chapter)
    }

    /// Record a walk from the previous consecutive date would write.
    var record: OfflineRecord {
        OfflineRecord(date: date.storageString, articleNo: articleNo,
                      searchDates: [date.storageString], chapters: chapterName.map { [$0] } ?? [])
    }
}

nonisolated enum OfflineChain {
    /// Old: 잠언 23, first date 2025/09/11 (default lastSeenOld 2025/09/10 + 1), article no 30000 + i.
    static func old(_ count: Int = 7, offsets: [Int]? = nil) -> [OfflineDevotion] {
        make(start: OfflineFixture.date(2025, 9, 11), book: "잠언", code: "pro", chapter: 23,
             baseNo: 30000, offsets: offsets ?? Array(0..<count))
    }

    /// New: 요한복음 5, first date 2020/07/12 (default lastSeenNew 2020/07/11 + 1), article no 40000 + i.
    static func new(_ count: Int = 7, offsets: [Int]? = nil) -> [OfflineDevotion] {
        make(start: OfflineFixture.date(2020, 7, 12), book: "요한복음", code: "jhn", chapter: 5,
             baseNo: 40000, offsets: offsets ?? Array(0..<count))
    }

    /// Each devotion covers 5 verses (1-5, 6-10, … 31-35, then 1-5 again).
    private static func make(start: DevotionDate, book: String, code: String, chapter: Int,
                             baseNo: Int, offsets: [Int]) -> [OfflineDevotion] {
        offsets.enumerated().map { i, offset in
            let date = OfflineFixture.adding(offset, to: start)
            let lo = (i % 7) * 5 + 1
            let title = "\(date.description)(\(OfflineFixture.weekday(date))) \(book) \(chapter):\(lo)-\(lo + 4)"
            return OfflineDevotion(date: date, title: title, articleNo: baseNo + i, chapterName: "\(code)-\(chapter)")
        }
    }
}

/// Fake homepage + bskorea. Records every request as "search=<date>", "no=<n>" or "bible=<code>-<chap>".
/// Search for an unknown date → 0-entry page. Unknown article / chapter → URLError(.fileDoesNotExist).
actor OfflineNetwork: DevotionHTMLFetching {
    enum Reply: Sendable {
        case html(String)
        case failure(any Error)
    }

    private var search: [String: String] = [:]
    private var article: [Int: String] = [:]
    private var bible: [String: String] = [:]
    private var overrides: [String: Reply] = [:]
    private var offline = false
    private var gated: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    private(set) var requested: [String] = []
    private(set) var succeeded: [String] = []

    init(old: [OfflineDevotion] = [], new: [OfflineDevotion] = [], articleHTML: String, bible: [String: String]) {
        for d in old + new {
            search[d.date.storageString] = d.searchPage
            article[d.articleNo] = articleHTML
        }
        self.bible = bible
    }

    static func standard(old: [OfflineDevotion], new: [OfflineDevotion]) throws -> OfflineNetwork {
        OfflineNetwork(old: old, new: new, articleHTML: try OfflineFixture.articleHTML(),
                       bible: try OfflineFixture.biblePages())
    }

    static func describe(_ url: URL) -> String {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
        if let no = value("no") { return "no=\(no)" }
        if let date = value("search") { return "search=\(date)" }
        if let book = value("book"), let chap = value("chap") { return "bible=\(book)-\(chap)" }
        return url.absoluteString
    }

    func set(_ key: String, _ reply: Reply) { overrides[key] = reply }
    func setOffline(_ value: Bool) { offline = value }
    func gate(_ key: String) { gated.insert(key) }

    func open(_ key: String) {
        gated.remove(key)
        let pending = waiting[key] ?? []
        waiting[key] = nil
        pending.forEach { $0.resume() }
    }

    func waitingCount(_ key: String) -> Int { waiting[key]?.count ?? 0 }

    func clearLog() {
        requested = []
        succeeded = []
    }

    private func park(_ key: String, _ c: CheckedContinuation<Void, Never>) {
        waiting[key, default: []].append(c)
    }

    func fetchHTML(from url: URL) async throws -> String {
        let key = Self.describe(url)
        requested.append(key)
        if gated.contains(key) {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                self.park(key, c)
            }
        }
        if offline { throw URLError(.notConnectedToInternet) }
        let reply: Reply
        if let override = overrides[key] {
            reply = override
        } else if key.hasPrefix("search=") {
            reply = .html(search[String(key.dropFirst("search=".count))] ?? OfflineFixture.emptySearchPage)
        } else if key.hasPrefix("no="), let no = Int(key.dropFirst("no=".count)), let html = article[no] {
            reply = .html(html)
        } else if key.hasPrefix("bible="), let html = bible[String(key.dropFirst("bible=".count))] {
            reply = .html(html)
        } else {
            reply = .failure(URLError(.fileDoesNotExist))
        }
        switch reply {
        case .html(let html):
            succeeded.append(key)
            return html
        case .failure(let error):
            throw error
        }
    }
}

/// Fake YouTube. `.fail`: every call throws URLError. `.reply`: fixed data.
/// `.gated`: each call parks until `release(index, with:)` (index = call order; nil data → URLError).
actor OfflineYouTube: YouTubeSearchFetching {
    enum Mode: Sendable {
        case fail
        case reply(Data)
        case gated
    }

    private let mode: Mode
    private var parked: [CheckedContinuation<Data?, Never>?] = []
    private(set) var callCount = 0

    init(_ mode: Mode) { self.mode = mode }

    var waitingCount: Int { parked.filter { $0 != nil }.count }

    func release(_ index: Int, with data: Data?) {
        guard index < parked.count, let c = parked[index] else { return }
        parked[index] = nil
        c.resume(returning: data)
    }

    func releaseAll() {
        for i in parked.indices { release(i, with: nil) }
    }

    private func park(_ c: CheckedContinuation<Data?, Never>) { parked.append(c) }

    func fetchSearchResponse(from url: URL) async throws -> Data {
        callCount += 1
        switch mode {
        case .fail:
            throw URLError(.notConnectedToInternet)
        case .reply(let data):
            return data
        case .gated:
            let data = await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
                self.park(c)
            }
            guard let data else { throw URLError(.notConnectedToInternet) }
            return data
        }
    }
}

nonisolated final class OfflineFailureSpy: FailureRecording, @unchecked Sendable {
    struct Item: Equatable {
        let surface: FailureSurface
        let cause: FailureCause
        let identifier: String
    }

    private let lock = NSLock()
    private var stored: [Item] = []

    var items: [Item] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ surface: FailureSurface, _ cause: FailureCause, identifier: String) {
        lock.lock()
        stored.append(Item(surface: surface, cause: cause, identifier: identifier))
        lock.unlock()
    }
}

/// Temp store directory + isolated UserDefaults per test.
@MainActor
final class OfflineEnv {
    static let rawKeys = ["readingProgress.lastSeenOld", "readingProgress.lastSeenNew"]

    let directory: URL
    let store: OfflineDevotionStore
    let suiteName = "test.offline.\(UUID().uuidString)"
    let defaults: UserDefaults
    let progress: ReadingProgressStore

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = OfflineDevotionStore(directory: directory)
        defaults = try #require(UserDefaults(suiteName: suiteName))
        progress = ReadingProgressStore(defaults: defaults)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
    }

    func fileURL(_ key: OfflineCacheKey) -> URL { directory.appendingPathComponent(key.fileName) }

    func fileExists(_ key: OfflineCacheKey) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(key).path)
    }

    func rawSnapshot() -> [String?] {
        Self.rawKeys.map { defaults.string(forKey: $0) }
    }

    /// Upserts each devotion's record and saves its search, article and chapter pages.
    func seed(_ devotions: [OfflineDevotion], _ testament: Testament) throws {
        let article = try OfflineFixture.articleHTML()
        let bible = try OfflineFixture.biblePages()
        for d in devotions {
            store.upsert(d.record, for: testament)
            #expect(try store.save(d.searchPage, for: d.searchKey))
            #expect(try store.save(article, for: d.articleKey))
            if let key = d.bibleKey, let name = d.chapterName {
                #expect(try store.save(try #require(bible[name]), for: key))
            }
        }
    }

    func prefetcher(_ network: any DevotionHTMLFetching,
                    failureLog: any FailureRecording = NoFailureRecording()) -> OfflinePrefetcher {
        OfflinePrefetcher(store: store, network: network, failureLog: failureLog)
    }

    func dates(_ testament: Testament) -> [String] {
        store.manifest().records(for: testament).map(\.date)
    }

    func invariantHolds() -> Bool {
        store.storedKeys().isSubset(of: store.manifest().allKeys)
    }
}

/// Polls `condition` with Task.yield (no sleeps). Returns its last value.
@MainActor
func offlineEventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<20_000 {
        if await condition() { return true }
        await Task.yield()
    }
    return await condition()
}

// MARK: - Tests

@MainActor
struct OfflineCacheTests {

    private static func date(_ y: Int, _ m: Int, _ d: Int) -> DevotionDate { OfflineFixture.date(y, m, d) }

    // AC-1: URL → key for the three page kinds, YouTube → nil; file names distinct and reversible
    @Test func ac1_keyFromURLAndFileNameRoundTrip() throws {
        let day = Self.date(2025, 9, 12)
        let search = try #require(DevotionSearchURL.url(date: day))
        let article = try #require(DevotionArticleURL.url(articleNo: 15155))
        let bible = try #require(BiblePassageURL.url(bookCode: "pro", chapter: 23))
        let youtube = try #require(DevotionVideoFinder.searchURL(query: "잠언 23:1-5", apiKey: "k"))

        #expect(OfflineCacheKey(url: search) == .search(day))
        #expect(OfflineCacheKey(url: article) == .article(15155))
        #expect(OfflineCacheKey(url: bible) == .bible(code: "pro", chapter: 23))
        #expect(OfflineCacheKey(url: youtube) == nil)

        let keys: [OfflineCacheKey] = [.search(day), .article(15155), .bible(code: "pro", chapter: 23)]
        #expect(keys.map(\.fileName) == ["search-2025-09-12.html", "article-15155.html", "bible-pro-23.html"])
        #expect(Set(keys.map(\.fileName)).count == 3)
        for key in keys {
            #expect(OfflineCacheKey(fileName: key.fileName) == key)
        }
        #expect(OfflineCacheKey(fileName: "manifest.json") == nil)
    }

    // AC-1 boundary: unparseable search date / unrelated URL / unknown file name → nil
    @Test func ac1_unknownInputsHaveNoKey() throws {
        let badDate = try #require(URL(string: "https://100church.org/home/board.php?board=cast&search=2025/13/40&shwhere=subject"))
        #expect(OfflineCacheKey(url: badDate) == nil)
        #expect(OfflineCacheKey(url: try #require(URL(string: "https://example.com/page"))) == nil)
        #expect(OfflineCacheKey(fileName: "notes.txt") == nil)
        #expect(OfflineCacheKey(fileName: "") == nil)
    }

    // AC-2: usable check per kind (same table as probe/cache-key.out)
    @Test func ac2_isUsablePerKind() throws {
        let search = OfflineCacheKey.search(Self.date(2025, 9, 12))
        let article = OfflineCacheKey.article(15155)
        let bible = OfflineCacheKey.bible(code: "pro", chapter: 23)

        for name in ["cast-search-date-20250912", "cast-search-date-20250914", "cast-search-date-20200714"] {
            #expect(search.isUsable(html: try OfflineFixture.html(name)) == true, "\(name)")
        }
        for name in ["cast-body-11480", "cast-body-15155", "cast-body-11518", "cast-body-12602"] {
            #expect(article.isUsable(html: try OfflineFixture.html(name)) == true, "\(name)")
        }
        for name in ["bskorea-GAE-pro-23", "bskorea-GAE-jhn-5"] {
            #expect(bible.isUsable(html: try OfflineFixture.html(name)) == true, "\(name)")
        }

        let searchPage = try OfflineFixture.html("cast-search-date-20250912")
        #expect(article.isUsable(html: searchPage) == false)
        #expect(bible.isUsable(html: searchPage) == false)
        #expect(search.isUsable(html: try OfflineFixture.html("bskorea-GAE-pro-23")) == false)
        #expect(search.isUsable(html: try OfflineFixture.html("cast-body-15155")) == false)

        #expect(search.isUsable(html: "") == false)
        #expect(article.isUsable(html: "") == false)
        #expect(bible.isUsable(html: "") == false)
    }

    // AC-3: save/read round trip; broken file → nil and removed; broken manifest → .empty
    @Test func ac3_storeRoundTripAndBrokenFiles() throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let d = OfflineChain.old(1)[0]
        let article = try OfflineFixture.articleHTML()

        env.store.upsert(d.record, for: .oldTestament)
        #expect(try env.store.save(article, for: d.articleKey) == true)
        #expect(env.store.html(for: d.articleKey) == article)
        #expect(env.fileExists(d.articleKey))

        try Data("broken".utf8).write(to: env.fileURL(d.articleKey))
        #expect(env.store.html(for: d.articleKey) == nil)
        #expect(env.fileExists(d.articleKey) == false)
        #expect(env.store.storedKeys().contains(d.articleKey) == false)

        // Not stored at all → nil
        #expect(env.store.html(for: .article(99999)) == nil)

        try Data("{not json".utf8).write(to: env.directory.appendingPathComponent("manifest.json"))
        #expect(env.store.manifest() == .empty)
    }

    // AC-27 boundary: record keys = every search date + article (if any) + every chapter
    @Test func ac27_recordKeysFromFields() throws {
        let noArticle = OfflineRecord(date: "2025/09/12", articleNo: nil,
                                      searchDates: ["2025/09/11", "2025/09/12"], chapters: [])
        #expect(noArticle.keys == [.search(Self.date(2025, 9, 11)), .search(Self.date(2025, 9, 12))])

        let full = OfflineRecord(date: "2025/09/12", articleNo: 7,
                                 searchDates: ["2025/09/12"], chapters: ["pro-23", "pro-24"])
        #expect(full.keys == [.search(Self.date(2025, 9, 12)), .article(7),
                              .bible(code: "pro", chapter: 23), .bible(code: "pro", chapter: 24)])
    }

    // AC-3 boundary: upsert of the same date replaces, never duplicates; other testament untouched
    @Test func ac3_upsertSameDateReplaces() throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let d = OfflineChain.old(1)[0]
        let e = OfflineChain.new(1)[0]
        env.store.upsert(d.record, for: .oldTestament)
        env.store.upsert(e.record, for: .newTestament)
        let replaced = OfflineRecord(date: d.date.storageString, articleNo: 31999,
                                     searchDates: [d.date.storageString], chapters: ["pro-23"])
        env.store.upsert(replaced, for: .oldTestament)

        #expect(env.store.manifest().records(for: .oldTestament) == [replaced])
        #expect(env.store.manifest().records(for: .newTestament) == [e.record])
        #expect(OfflineManifest.empty.records(for: .oldTestament).isEmpty)
        #expect(OfflineManifest.empty.allKeys.isEmpty)
    }

    // AC-4: cached fetcher serves stored pages without network, never writes, falls back on broken copies
    @Test func ac4_cachedFetcherIsReadOnly() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let chain = OfflineChain.old(2)
        let stored = chain[0]
        let missing = chain[1]
        env.store.upsert(stored.record, for: .oldTestament)
        env.store.upsert(missing.record, for: .oldTestament)   // owned, so a write would be accepted
        let cachedHTML = try OfflineFixture.articleHTML()
        #expect(try env.store.save(cachedHTML, for: stored.articleKey))

        let networkHTML = try OfflineFixture.html("cast-body-11480")
        let network = OfflineNetwork(old: chain, articleHTML: networkHTML, bible: [:])
        let fetcher = CachedHTMLFetcher(store: env.store, network: network)

        let hit = try await fetcher.fetchHTML(from: try #require(DevotionArticleURL.url(articleNo: stored.articleNo)))
        #expect(hit == cachedHTML)
        #expect(await network.requested == [])

        let miss = try await fetcher.fetchHTML(from: try #require(DevotionArticleURL.url(articleNo: missing.articleNo)))
        #expect(miss == networkHTML)
        #expect(await network.requested == ["no=\(missing.articleNo)"])
        #expect(env.store.storedKeys().contains(missing.articleKey) == false)
        #expect(env.fileExists(missing.articleKey) == false)

        // Broken stored copy → network
        try Data("broken".utf8).write(to: env.fileURL(stored.articleKey))
        let fallback = try await fetcher.fetchHTML(from: try #require(DevotionArticleURL.url(articleNo: stored.articleNo)))
        #expect(fallback == networkHTML)
        #expect(await network.requested == ["no=\(missing.articleNo)", "no=\(stored.articleNo)"])
    }

    // AC-4 boundary: network errors pass through unchanged when nothing is stored
    @Test func ac4_networkErrorPassesThrough() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let network = try OfflineNetwork.standard(old: [], new: [])
        await network.setOffline(true)
        let fetcher = CachedHTMLFetcher(store: env.store, network: network)
        let url = try #require(DevotionSearchURL.url(date: Self.date(2025, 9, 11)))
        await #expect(throws: URLError.self) {
            _ = try await fetcher.fetchHTML(from: url)
        }
        #expect(await network.requested == ["search=2025/09/11"])
    }

    // AC-27 (invariant): stored keys ⊆ manifest keys through save / prune / foreign file
    @Test func ac27_storedKeysStayInsideManifest() throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let d = OfflineChain.old(1)[0]
        let article = try OfflineFixture.articleHTML()
        let bible = try #require(try OfflineFixture.biblePages()["pro-23"])

        // ① key no record owns → not written
        #expect(try env.store.save(article, for: d.articleKey) == false)
        #expect(env.store.storedKeys().isEmpty)
        #expect(env.fileExists(d.articleKey) == false)
        #expect(env.invariantHolds())

        // ② owned keys → written; prune past the record → all gone, later save refused
        env.store.upsert(d.record, for: .oldTestament)
        #expect(env.invariantHolds())
        #expect(try env.store.save(d.searchPage, for: d.searchKey) == true)
        #expect(try env.store.save(article, for: d.articleKey) == true)
        #expect(try env.store.save(bible, for: try #require(d.bibleKey)) == true)
        #expect(env.store.storedKeys() == d.record.keys)
        #expect(d.record.keys == [d.searchKey, d.articleKey, try #require(d.bibleKey)])
        #expect(env.invariantHolds())

        env.store.prune(.oldTestament, lastSeen: OfflineFixture.adding(1, to: d.date))
        #expect(env.store.storedKeys().isEmpty)
        #expect(env.store.manifest().records(for: .oldTestament).isEmpty)
        #expect(env.invariantHolds())
        #expect(try env.store.save(article, for: d.articleKey) == false)
        #expect(env.fileExists(d.articleKey) == false)
        #expect(env.invariantHolds())

        // ③ a file the manifest does not know is removed by any prune
        try Data(article.utf8).write(to: env.directory.appendingPathComponent("article-999.html"))
        #expect(env.store.storedKeys() == [.article(999)])
        env.store.prune(.newTestament, lastSeen: OfflineFixture.date(2020, 7, 11))
        #expect(env.store.storedKeys().isEmpty)
        #expect(FileManager.default.fileExists(atPath: env.directory.appendingPathComponent("article-999.html").path) == false)
        #expect(env.invariantHolds())
    }

    // AC-15: "다 봤어요" on old d2 (via DevotionScreenModel) drops d1 files only; d2, d3 and new e1 stay
    @Test func ac15_markSeenPrunesOlderRecordsOfThatTestament() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(3)
        let new = OfflineChain.new(1)
        try env.seed(old, .oldTestament)
        try env.seed(new, .newTestament)
        let network = try OfflineNetwork.standard(old: old, new: new)
        await network.setOffline(true)

        let model = DevotionScreenModel(
            testament: .oldTestament,
            entry: try old[1].entry(),
            store: env.progress,
            fetcher: CachedHTMLFetcher(store: env.store, network: network),
            searcher: OfflineYouTube(.fail),
            apiKey: nil,
            offlineStore: env.store
        )
        await model.load()
        guard case .showing = model.state else {
            Issue.record("expected .showing, got \(model.state)")
            return
        }
        model.markSeen()
        #expect(env.progress.storedProgress().lastSeenOld == old[1].date)

        let keys = env.store.storedKeys()
        #expect(keys.contains(old[0].articleKey) == false)
        #expect(keys.contains(old[0].searchKey) == false)
        #expect(env.fileExists(old[0].articleKey) == false)
        #expect(keys.contains(old[1].articleKey))
        #expect(keys.contains(old[1].searchKey))
        #expect(keys.contains(old[2].articleKey))
        #expect(keys.contains(old[2].searchKey))
        #expect(keys.contains(try #require(old[1].bibleKey)))
        #expect(new[0].record.keys.isSubset(of: keys))
        #expect(env.dates(.oldTestament) == [old[1].date.storageString, old[2].date.storageString])
        #expect(env.dates(.newTestament) == [new[0].date.storageString])
        #expect(env.invariantHolds())
    }

    // AC-16: a chapter is deleted only when no remaining record (either testament) uses it
    @Test func ac16_sharedChapterSurvivesPrune() throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let page = try #require(try OfflineFixture.biblePages()["pro-23"])
        let article = try OfflineFixture.articleHTML()
        let x = OfflineRecord(date: "2025/09/09", articleNo: 1, searchDates: ["2025/09/09"], chapters: ["pro-22"])
        let a = OfflineRecord(date: "2025/09/10", articleNo: 2, searchDates: ["2025/09/10"], chapters: ["pro-23"])
        let b = OfflineRecord(date: "2025/09/11", articleNo: 3, searchDates: ["2025/09/11"], chapters: ["pro-23"])
        for r in [x, a, b] { env.store.upsert(r, for: .oldTestament) }
        #expect(try env.store.save(page, for: .bible(code: "pro", chapter: 22)))
        #expect(try env.store.save(page, for: .bible(code: "pro", chapter: 23)))
        for no in [1, 2, 3] { #expect(try env.store.save(article, for: .article(no))) }

        env.store.prune(.oldTestament, lastSeen: OfflineFixture.date(2025, 9, 11))
        let keys = env.store.storedKeys()
        #expect(keys.contains(.bible(code: "pro", chapter: 22)) == false)
        #expect(keys.contains(.bible(code: "pro", chapter: 23)))
        #expect(keys.contains(.article(1)) == false)
        #expect(keys.contains(.article(2)) == false)
        #expect(keys.contains(.article(3)))
        #expect(env.store.manifest().records(for: .oldTestament) == [b])
        #expect(env.invariantHolds())
    }

    // AC-16 cross-testament: a new-testament record using the same chapter keeps it after the old prune
    @Test func ac16_chapterUsedByOtherTestamentSurvives() throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let page = try #require(try OfflineFixture.biblePages()["pro-23"])
        let x = OfflineRecord(date: "2025/09/09", articleNo: 1, searchDates: ["2025/09/09"], chapters: ["pro-22"])
        let n = OfflineRecord(date: "2020/07/12", articleNo: 4, searchDates: ["2020/07/12"], chapters: ["pro-22"])
        env.store.upsert(x, for: .oldTestament)
        env.store.upsert(n, for: .newTestament)
        #expect(try env.store.save(page, for: .bible(code: "pro", chapter: 22)))

        env.store.prune(.oldTestament, lastSeen: OfflineFixture.date(2025, 9, 11))
        #expect(env.store.manifest().records(for: .oldTestament).isEmpty)
        #expect(env.store.storedKeys() == [.bible(code: "pro", chapter: 22)])
        #expect(env.invariantHolds())
    }

    // AC-16 pure: OfflineManifest.pruned keeps date == lastSeen, drops earlier, leaves the other testament
    @Test func ac16_manifestPrunedIsPure() throws {
        let old = OfflineChain.old(3).map(\.record)
        let new = OfflineChain.new(2).map(\.record)
        var m = OfflineManifest.empty
        for r in old { m = m.upserting(r, for: .oldTestament) }
        for r in new { m = m.upserting(r, for: .newTestament) }

        let p = m.pruned(.oldTestament, lastSeen: OfflineFixture.date(2025, 9, 12))
        #expect(p.records(for: .oldTestament) == Array(old[1...]))
        #expect(p.records(for: .newTestament) == new)
        #expect(m.records(for: .oldTestament) == old)   // input untouched
        #expect(p.allKeys == Set(old[1...].flatMap(\.keys) + new.flatMap(\.keys)))
    }

    // AC-17: earlier lastSeen deletes nothing; lastSeen=d4 drops d1-d3; next prefetch fetches only d8-d11
    @Test(.timeLimit(.minutes(1)))
    func ac17_rewindAndRefill() async throws {
        let env = try OfflineEnv()
        defer { env.cleanup() }
        let old = OfflineChain.old(11)
        let new = OfflineChain.new(7)
        let network = try OfflineNetwork.standard(old: old, new: new)
        await env.prefetcher(network).prefetch(progressStore: env.progress)
        #expect(env.dates(.oldTestament) == old[0..<7].map(\.date.storageString))

        let keysBefore = env.store.storedKeys()
        let manifestBefore = env.store.manifest()
        env.store.prune(.oldTestament, lastSeen: OfflineFixture.date(2025, 9, 1))
        #expect(env.store.storedKeys() == keysBefore)
        #expect(env.store.manifest() == manifestBefore)

        env.store.prune(.oldTestament, lastSeen: old[3].date)
        #expect(env.dates(.oldTestament) == old[3..<7].map(\.date.storageString))
        for d in old[0..<3] {
            #expect(env.fileExists(d.articleKey) == false)
            #expect(env.fileExists(d.searchKey) == false)
        }

        env.progress.markSeen(.oldTestament, date: old[3].date)
        await network.clearLog()
        await env.prefetcher(network).prefetch(progressStore: env.progress)

        let expected = Set(old[7..<11].flatMap { ["search=\($0.date.storageString)", "no=\($0.articleNo)"] })
        #expect(Set(await network.requested) == expected)
        #expect(await network.requested.count == 8)

        let records = env.store.manifest().records(for: .oldTestament).filter { $0.date > old[3].date.storageString }
        #expect(records.map(\.date) == old[4..<11].map(\.date.storageString))
        #expect(records.allSatisfy { env.store.isComplete($0) })
        #expect(env.invariantHolds())
    }
}
