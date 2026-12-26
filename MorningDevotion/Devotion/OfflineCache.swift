//
//  OfflineCache.swift
//  MorningDevotion
//
//  F-12 offline devotion cache: keys, manifest, file store and the read-only cached fetcher.
//

import Foundation

/// What a stored page is. File names are derived from it (see `fileName`).
nonisolated enum OfflineCacheKey: Hashable, Sendable {
    /// Each title style is its own page: a stored 0-result page of one must not answer for another.
    case search(DevotionDate, DevotionDateStyle = .padded)
    case article(Int)
    case bible(code: String, chapter: Int)

    /// search= (DevotionSearchQuery(term:)) / no= (Int) / book= + chap= ; anything else → nil.
    init?(url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }
        if let no = value("no") {
            guard let number = Int(no) else { return nil }
            self = .article(number)
            return
        }
        if let search = value("search") {
            guard let query = DevotionSearchQuery(term: search) else { return nil }
            self = .search(query.date, query.style)
            return
        }
        if let book = value("book"), let chap = value("chap") {
            guard !book.isEmpty, let chapter = Int(chap) else { return nil }
            self = .bible(code: book, chapter: chapter)
            return
        }
        return nil
    }

    /// Inverse of `fileName`; nil for manifest.json and unknown names.
    init?(fileName: String) {
        guard fileName.hasSuffix(".html") else { return nil }
        let parts = fileName.dropLast(".html".count)
            .split(separator: "-", omittingEmptySubsequences: false)
            .map(String.init)
        switch parts.first ?? "" {
        case "search":
            guard parts.count == 4 || parts.count == 5,
                  let date = DevotionDate(storageString: parts[1...3].joined(separator: "/"))
            else { return nil }
            if parts.count == 4 {
                self = .search(date)
            } else {
                guard let style = DevotionDateStyle(rawValue: parts[4]), style != .padded else { return nil }
                self = .search(date, style)
            }
        case "article":
            guard parts.count == 2, let number = Int(parts[1]) else { return nil }
            self = .article(number)
        case "bible":
            guard parts.count == 3, !parts[1].isEmpty, let chapter = Int(parts[2]) else { return nil }
            self = .bible(code: parts[1], chapter: chapter)
        default:
            return nil
        }
    }

    /// "search-2025-09-12.html", "search-2025-12-09-bare.html", "article-15155.html", "bible-pro-23.html".
    var fileName: String {
        switch self {
        case .search(let date, let style):
            let suffix = style == .padded ? "" : "-\(style.rawValue)"
            return "search-\(date.storageString.replacingOccurrences(of: "/", with: "-"))\(suffix).html"
        case .article(let number): return "article-\(number).html"
        case .bible(let code, let chapter): return "bible-\(code)-\(chapter).html"
        }
    }

    /// search: parsePage succeeds (0 entries ok) / article: parseResult succeeds / bible: ≥ 1 verse
    func isUsable(html: String) -> Bool {
        parseFailure(html: html) == nil
    }

    /// The step that rejects `html` for this kind of page; nil when it is usable.
    func parseFailure(html: String) -> ParseStage? {
        switch self {
        case .search:
            if case .failure(let stage) = DevotionListParser.parsePage(fromHTML: html) { return stage }
            return nil
        case .article:
            if case .failure(let stage) = DevotionArticleParser.parseResult(html: html) { return stage }
            return nil
        case .bible:
            return BibleChapterParser.parse(html: html).isEmpty ? .bibleNoVerses : nil
        }
    }
}

/// One prefetched devotion and the pages it needs.
nonisolated struct OfflineRecord: Codable, Equatable, Sendable {
    let date: String            // DevotionDate.storageString
    let articleNo: Int?
    let searchDates: [String]   // DevotionSearchQuery.term, in search order (before F-13: padded dates only)
    let chapters: [String]      // "pro-23"; [] when the book has no code

    var keys: Set<OfflineCacheKey> {
        var result = Set<OfflineCacheKey>()
        for text in searchDates {
            if let query = DevotionSearchQuery(term: text) { result.insert(.search(query.date, query.style)) }
        }
        if let articleNo { result.insert(.article(articleNo)) }
        for name in chapters {
            if let dash = name.lastIndex(of: "-"),
               let chapter = Int(name[name.index(after: dash)...]) {
                result.insert(.bible(code: String(name[..<dash]), chapter: chapter))
            }
        }
        return result
    }
}

nonisolated struct OfflineManifest: Codable, Equatable, Sendable {
    var old: [OfflineRecord]
    var new: [OfflineRecord]

    static let empty = OfflineManifest(old: [], new: [])

    func records(for testament: Testament) -> [OfflineRecord] {
        switch testament {
        case .oldTestament: return old
        case .newTestament: return new
        }
    }

    /// Same date replaces in place; a new date is inserted in date order.
    func upserting(_ record: OfflineRecord, for testament: Testament) -> OfflineManifest {
        var records = records(for: testament)
        if let index = records.firstIndex(where: { $0.date == record.date }) {
            records[index] = record
        } else {
            records.append(record)
            records.sort { $0.date < $1.date }
        }
        return replacing(records, for: testament)
    }

    /// Keys of both testaments' records.
    var allKeys: Set<OfflineCacheKey> {
        (old + new).reduce(into: Set<OfflineCacheKey>()) { $0.formUnion($1.keys) }
    }

    /// Drops `testament` records with date < lastSeen; the other testament is untouched.
    func pruned(_ testament: Testament, lastSeen: DevotionDate) -> OfflineManifest {
        let cutoff = lastSeen.storageString
        return replacing(records(for: testament).filter { $0.date >= cutoff }, for: testament)
    }

    private func replacing(_ records: [OfflineRecord], for testament: Testament) -> OfflineManifest {
        var copy = self
        switch testament {
        case .oldTestament: copy.old = records
        case .newTestament: copy.new = records
        }
        return copy
    }
}

/// Thread-safe (one NSLock) file store. All methods synchronous.
/// Invariant: storedKeys() ⊆ manifest().allKeys whenever the lock is free.
nonisolated final class OfflineDevotionStore: @unchecked Sendable {
    static let folderName = "OfflineDevotions"
    private static let manifestName = "manifest.json"

    private let directory: URL
    private let lock = NSLock()

    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    static func applicationSupport(fileManager: FileManager = .default) -> OfflineDevotionStore? {
        guard let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = base.appendingPathComponent(folderName, isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        return OfflineDevotionStore(directory: directory)
    }

    /// Unreadable / non-UTF-8 / !key.isUsable → file removed, nil.
    func html(for key: OfflineCacheKey) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL(key)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if let data = try? Data(contentsOf: url),
           let html = String(data: data, encoding: .utf8),
           key.isUsable(html: html) {
            return html
        }
        try? FileManager.default.removeItem(at: url)
        return nil
    }

    /// Writes (atomically) only if some manifest record owns `key`; returns whether it wrote.
    /// The ownership check and the write share one lock hold, so a concurrent prune cannot slip between them.
    @discardableResult
    func save(_ html: String, for key: OfflineCacheKey) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard readManifest().allKeys.contains(key) else { return false }
        try Data(html.utf8).write(to: fileURL(key), options: .atomic)
        return true
    }

    func manifest() -> OfflineManifest {
        lock.lock()
        defer { lock.unlock() }
        return readManifest()
    }

    /// A replaced record may own fewer keys than before; files nobody owns any more go in the same hold.
    func upsert(_ record: OfflineRecord, for testament: Testament) {
        lock.lock()
        defer { lock.unlock() }
        let updated = readManifest().upserting(record, for: testament)
        writeManifest(updated)
        removeFiles(notIn: updated.allKeys)
    }

    /// manifest.pruned → delete storedKeys() − new.allKeys → write manifest. All under the lock.
    /// Files go first: a crash in between leaves "manifest has it, file is gone" (refetched later),
    /// never a file the manifest does not know.
    func prune(_ testament: Testament, lastSeen: DevotionDate) {
        lock.lock()
        defer { lock.unlock() }
        let updated = readManifest().pruned(testament, lastSeen: lastSeen)
        removeFiles(notIn: updated.allKeys)
        writeManifest(updated)
    }

    /// Test / diagnostic aid: every key the record needs is on disk.
    func isComplete(_ record: OfflineRecord) -> Bool {
        record.articleNo != nil && record.keys.isSubset(of: storedKeys())
    }

    /// From file names via init?(fileName:).
    func storedKeys() -> Set<OfflineCacheKey> {
        lock.lock()
        defer { lock.unlock() }
        return listKeys()
    }

    // MARK: Lock-held helpers

    private func fileURL(_ key: OfflineCacheKey) -> URL {
        directory.appendingPathComponent(key.fileName)
    }

    private var manifestURL: URL {
        directory.appendingPathComponent(Self.manifestName)
    }

    private func listKeys() -> Set<OfflineCacheKey> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.compactMap { OfflineCacheKey(fileName: $0) })
    }

    private func removeFiles(notIn keep: Set<OfflineCacheKey>) {
        for key in listKeys().subtracting(keep) {
            try? FileManager.default.removeItem(at: fileURL(key))
        }
    }

    private func readManifest() -> OfflineManifest {
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(OfflineManifest.self, from: data)
        else { return .empty }
        return manifest
    }

    private func writeManifest(_ manifest: OfflineManifest) {
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }
}

/// Read-only cache in front of the network (FR-2, FR-3). Never writes.
nonisolated struct CachedHTMLFetcher: DevotionHTMLFetching {
    private let store: OfflineDevotionStore
    private let network: any DevotionHTMLFetching

    init(store: OfflineDevotionStore, network: any DevotionHTMLFetching) {
        self.store = store
        self.network = network
    }

    func fetchHTML(from url: URL) async throws -> String {
        if let key = OfflineCacheKey(url: url), let html = store.html(for: key) {
            return html
        }
        return try await network.fetchHTML(from: url)
    }
}
