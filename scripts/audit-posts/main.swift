// Built by run.sh together with MorningDevotion/Devotion/*.swift; not part of the app target.
import Foundation

struct Post { let no: Int; let title: String; let entry: DevotionEntry? }

/// Already looked at (2026-12-26). Printed apart so that new problems stand out.
let known: [Int: String] = [
    13436: "지도 다운로드 글 (묵상 아님)",
    12833: "평면도 다운로드 글 (묵상 아님)",
    13906: "제목 날짜가 다른 글과 겹침",
    13773: "제목 날짜가 다른 글과 겹침",
    13455: "제목 날짜가 다른 글과 겹침",
    12625: "제목 날짜가 다른 글과 겹침",
    12448: "제목 오타 (요한계시록 22장은 21절까지)",
    11697: "사도행전 24:7 은 성경 사이트에도 없음",
]

func stop(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

guard CommandLine.arguments.count == 3, let from = DevotionDate(storageString: CommandLine.arguments[2]) else {
    stop("날짜는 yyyy/MM/dd 형식이어야 합니다 (예: 2026/12/24)")
}
let cache = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)

// MARK: Download

func download(_ url: URL) async throws -> String {
    for attempt in 1...3 {
        do { return try await URLSessionHTMLFetcher().fetchHTML(from: url) } catch {
            if attempt == 3 { throw error }
            try await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }
    fatalError("unreachable")
}

func cached(_ name: String) -> URL { cache.appendingPathComponent(name + ".html") }

func page(_ name: String, _ url: URL) async throws -> String {
    if let html = try? String(contentsOf: cached(name), encoding: .utf8) { return html }
    let html = try await download(url)
    try html.write(to: cached(name), atomically: true, encoding: .utf8)
    return html
}

/// Three requests at a time, to go easy on the sites.
func fetchAll(_ label: String, _ jobs: [(name: String, url: URL)]) async throws {
    let missing = jobs.filter { !FileManager.default.fileExists(atPath: cached($0.name).path) }
    print("\(label): \(jobs.count)개 중 \(missing.count)개를 새로 받습니다")
    try await withThrowingTaskGroup(of: Void.self) { group in
        for (i, job) in missing.enumerated() {
            if i >= 3 { try await group.next() }
            group.addTask { _ = try await page(job.name, job.url) }
        }
        try await group.waitForAll()
    }
}

/// Newest first, down to the first list page that has only posts older than `from`.
func loadPosts() async throws -> [Post] {
    var posts: [Post] = []
    var seen = Set<Int>()
    for number in 1... {
        let url = URL(string: "https://100church.org/home/board.php?board=cast&config=6&page=\(number)&category=6")!
        let html = try await download(url)
        if case .failure(let stage) = DevotionListParser.parsePage(fromHTML: html) {
            stop("목록 \(number)쪽을 읽지 못했습니다 (\(stage.label)). 사이트 구조가 바뀌었는지 확인하세요")
        }
        var added = 0
        for link in DevotionListParser.extractLinks(fromHTML: html) {
            guard let no = link.articleNo, seen.insert(no).inserted else { continue }
            var entry = DevotionTitleParser.parse(link.title)
            entry?.articleNo = no
            posts.append(Post(no: no, title: link.title, entry: entry))
            added += 1
        }
        let dates = posts.suffix(added).compactMap { $0.entry?.date }
        if added == 0 || (!dates.isEmpty && dates.allSatisfy { $0 < from }) { break }
    }
    guard let last = posts.lastIndex(where: { ($0.entry?.date).map { $0 >= from } ?? false }) else { return [] }
    return posts[...last].filter { $0.entry.map { $0.date >= from } ?? true }
}

// MARK: Offline copies of the two sites

/// Same rules as the church site: part of the title matches, newest first, nine rows on the first page.
struct Board: DevotionHTMLFetching {
    let posts: [Post]
    func fetchHTML(from url: URL) async throws -> String {
        let query = (url.absoluteString.removingPercentEncoding ?? "").components(separatedBy: "&search=").last ?? ""
        let term = query.components(separatedBy: "&")[0]
        let rows = posts.lazy.filter { $0.title.contains(term) }.prefix(9).map { post -> String in
            let title = post.title.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            return "<a href='board.php?board=cast&no=\(post.no)' class=subjectColor>\(title)</a>"
        }
        return "<table id=mainIndexTable>" + rows.joined() + "</table>"
    }
}

struct SavedBible: DevotionHTMLFetching {
    func fetchHTML(from url: URL) async throws -> String {
        guard case .bible(let code, let chapter)? = OfflineCacheKey(url: url) else { throw DevotionLoadError.invalidURL }
        return try String(contentsOf: cached("bible-\(code)-\(chapter)"), encoding: .utf8)
    }
}

// MARK: Report

var newProblems = 0
func report(_ title: String, _ items: [(no: Int, text: String)]) {
    let fresh = items.filter { known[$0.no] == nil }
    let old = items.filter { known[$0.no] != nil }
    newProblems += fresh.count
    print("\n[\(fresh.isEmpty ? "정상" : "확인 필요")] \(title): \(fresh.count)개")
    for item in fresh { print("  - \(item.no)  \(item.text)") }
    for item in old { print("  · (이미 아는 것) \(item.no)  \(item.text) — \(known[item.no]!)") }
}

do {
    print("글 목록을 받는 중…")
    let posts = try await loadPosts()
    let entries = posts.compactMap(\.entry)
    guard let newest = entries.map(\.date).max() else { stop("\(from) 이후 글이 없습니다") }

    try await fetchAll("묵상 글", entries.compactMap { entry in
        entry.articleNo.flatMap { no in DevotionArticleURL.url(articleNo: no).map { ("article-\(no)", $0) } }
    })
    var chapters: [String: URL] = [:]
    for entry in entries {
        guard let p = entry.passage, let code = BibleBookCode.code(for: p.book), p.endChapter >= p.chapter else { continue }
        for c in p.chapter...p.endChapter { chapters["bible-\(code)-\(c)"] = BiblePassageURL.url(bookCode: code, chapter: c) }
    }
    try await fetchAll("성경 장", chapters.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })

    print("\n글 \(posts.count)개를 점검했습니다 (\(from) ~ \(newest))")

    report("제목에서 날짜를 읽지 못하는 글", posts.filter { $0.entry == nil }.map { ($0.no, $0.title) })

    // Walk forward the way the app does; when it gets stuck, note it and go on from the next known date.
    let board = Board(posts: posts)
    let dates = Set(entries.map(\.date.storageString)).sorted()
    var reached = Set<Int>()
    var stuck: [(no: Int, text: String)] = []
    var current = from.addingDays(-1)
    while current < newest {
        if let next = try await NextDevotionSearch.findNext(after: current, using: board) {
            reached.insert(next.articleNo ?? 0)
            current = next.date
        } else {
            guard let later = dates.first(where: { $0 > current.storageString }),
                  let date = DevotionDate(storageString: later) else { break }
            stuck.append((0, "\(current) 다음에서 멈춤 (다음 글은 \(later))"))
            current = date.addingDays(-1)
            // The next post may itself be unreachable; step over it so that the walk always moves on.
            if try await NextDevotionSearch.findNext(after: current, using: board) == nil { current = date }
        }
    }
    report("이어 읽다가 멈추는 곳", stuck)
    report("이어 읽을 때 건너뛰는 글", entries.filter { !reached.contains($0.articleNo ?? 0) }
        .map { ($0.articleNo ?? 0, "\($0.date) \($0.passageText)") })

    var unopened: [(no: Int, text: String)] = [], bible: [(no: Int, text: String)] = []
    var noLabel = 0, noText = 0, noButton = 0
    for entry in entries {
        let no = entry.articleNo ?? 0
        let name = "\(entry.date) \(entry.passageText)"
        let html = try String(contentsOf: cached("article-\(no)"), encoding: .utf8)
        switch DevotionArticleParser.parseResult(html: html) {
        case .failure(let stage):
            unopened.append((no, "\(name) (\(stage.label))"))
            // Could be a one-time error page: download it again next time.
            try? FileManager.default.removeItem(at: cached("article-\(no)"))
        case .success(let article):
            if article.isMissingPassageLabel { noLabel += 1 }
            if article.hasNoText { noText += 1 }
        }
        guard let passage = entry.passage, BibleBookCode.code(for: passage.book) != nil else { noButton += 1; continue }
        switch await BiblePassageLoader.loadResult(passage, title: entry.passageText, using: SavedBible()) {
        case .failure(let cause):
            bible.append((no, "\(name) (\(cause.label))"))
        case .success(let text):
            for section in text.sections {
                for (a, b) in zip(section.verses, section.verses.dropFirst()) where b.number != a.endNumber + 1 {
                    bible.append((no, "\(name) (\(section.chapter)장 \(a.label)절 다음이 \(b.label)절)"))
                }
            }
        }
    }
    report("열리지 않는 글", unopened)
    report("성경 본문이 안 열리거나 절이 빠지는 글", bible)
    print("\n참고: 라벨 없이 전체를 보여주는 글 \(noLabel)개 · 글자가 없는 글 \(noText)개 · 성경 버튼이 없는 글 \(noButton)개")
    print(newProblems == 0 ? "결과: 새로운 문제 없음" : "결과: 새로운 문제 \(newProblems)개")
    exit(newProblems == 0 ? 0 : 1)
} catch {
    stop("점검을 끝내지 못했습니다: \(error)")
}
