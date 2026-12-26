//
//  OfflinePrefetcher.swift
//  MorningDevotion
//
//  F-12: walks the next 7 devotions per testament and stores their pages (DESIGN 3-4).
//

import Foundation

@MainActor protocol DevotionPrefetching: AnyObject {
    func prefetch(progressStore: ReadingProgressStore) async
}

@MainActor
final class OfflinePrefetcher: DevotionPrefetching {
    static let windowSize = 7

    private let store: OfflineDevotionStore
    private let network: any DevotionHTMLFetching
    private let failureLog: any FailureRecording

    private(set) var isRunning = false

    init(
        store: OfflineDevotionStore,
        network: any DevotionHTMLFetching,
        failureLog: any FailureRecording = NoFailureRecording()
    ) {
        self.store = store
        self.network = network
        self.failureLog = failureLog
    }

    /// Reads lastSeen from progressStore at start and again at each testament's end.
    /// Old and new walk concurrently. Returns immediately if a run is in progress.
    func prefetch(progressStore: ReadingProgressStore) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        async let old: Void = walk(.oldTestament, progressStore: progressStore)
        async let new: Void = walk(.newTestament, progressStore: progressStore)
        await old
        await new
    }

    // MARK: Walk

    private enum Piece {
        case ready(String, fetched: Bool)
        /// Cancelled or no connection: stop the testament quietly.
        case stop
        case failed(FailureCause)
    }

    private enum Found {
        case entry(DevotionEntry, searches: [DevotionSearchQuery], fetched: [(OfflineCacheKey, String)])
        case stop
    }

    private func walk(_ testament: Testament, progressStore: ReadingProgressStore) async {
        var after = progressStore.storedProgress().lastSeen(for: testament)
        store.prune(testament, lastSeen: after)

        for _ in 0..<Self.windowSize {
            guard case .entry(let entry, let searches, let fetched) = await findNext(after: after) else { break }

            // The record goes in before its pages so that save() accepts them.
            let record = OfflineRecord(
                date: entry.date.storageString,
                articleNo: entry.articleNo,
                searchDates: searches.map(\.term),
                chapters: Self.chapterNames(for: entry)
            )
            store.upsert(record, for: testament)
            for (key, html) in fetched {
                _ = try? store.save(html, for: key)
            }
            guard await fetchPages(for: entry) else { break }
            after = entry.date
        }

        // "다 봤어요" may have moved lastSeen while this walk ran.
        store.prune(testament, lastSeen: progressStore.storedProgress().lastSeen(for: testament))
    }

    /// Date searches after `after`, stopping at the first day with a newer entry.
    /// Pages fetched from the network are returned, not saved: they need their record first,
    /// and a run of empty days must leave nothing behind.
    private func findNext(after: DevotionDate) async -> Found {
        var searched: [DevotionSearchQuery] = []
        var fetched: [(OfflineCacheKey, String)] = []
        for offset in 1...NextDevotionSearch.maxDays {
            let day = after.addingDays(offset)
            // Same order and stop rule as DevotionDaySearch.first.
            for query in DevotionSearchQuery.all(for: day) {
                guard let url = DevotionSearchURL.url(query) else { return .stop }
                let key = OfflineCacheKey.search(query.date, query.style)
                let html: String
                switch await obtain(key, url: url) {
                case .stop:
                    return .stop
                case .failed(let cause):
                    failureLog.record(.main, cause, identifier: FailureIdentifier.main(after: after))
                    return .stop
                case .ready(let page, let wasFetched):
                    html = page
                    if wasFetched { fetched.append((key, page)) }
                }
                searched.append(query)
                if case .success(let entries) = DevotionListParser.parsePage(fromHTML: html),
                   let next = NextDevotionPicker.nextEntry(in: entries, after: after, through: day) {
                    return .entry(next, searches: searched, fetched: fetched)
                }
            }
        }
        return .stop
    }

    /// Article and chapter pages of one devotion. false = stop the testament.
    private func fetchPages(for entry: DevotionEntry) async -> Bool {
        let articleID = FailureIdentifier.article(entry)
        guard let no = entry.articleNo, let articleURL = DevotionArticleURL.url(articleNo: no) else {
            failureLog.record(.article, .missingArticleNumber, identifier: articleID)
            return true
        }
        switch await obtain(.article(no), url: articleURL) {
        case .stop: return false
        case .failed(let cause): return keepWalking(after: cause, .article, articleID)
        case .ready(let html, let wasFetched): if wasFetched { save(html, .article(no)) }
        }

        guard let passage = entry.passage, passage.chapter >= 1, passage.endChapter >= passage.chapter,
              let code = BibleBookCode.code(for: passage.book) else { return true }
        let bibleID = FailureIdentifier.bible(passage, title: entry.passageText)
        for chapter in passage.chapter...passage.endChapter {
            guard let url = BiblePassageURL.url(bookCode: code, chapter: chapter) else { return true }
            let key = OfflineCacheKey.bible(code: code, chapter: chapter)
            switch await obtain(key, url: url) {
            case .stop: return false
            case .failed(let cause):
                if !keepWalking(after: cause, .bible, bibleID) { return false }
                return true   // skip the rest of this devotion
            case .ready(let html, let wasFetched): if wasFetched { save(html, key) }
            }
        }
        return true
    }

    /// Records a page failure. HTTP errors stop the testament; anything else skips only this devotion.
    private func keepWalking(after cause: FailureCause, _ surface: FailureSurface, _ identifier: String) -> Bool {
        failureLog.record(surface, cause, identifier: identifier)
        if case .response = cause.kind { return false }
        return true
    }

    private func save(_ html: String, _ key: OfflineCacheKey) {
        _ = try? store.save(html, for: key)
    }

    /// Stored copy if usable, else network. A fetched page is only checked here, never saved.
    private func obtain(_ key: OfflineCacheKey, url: URL) async -> Piece {
        if let html = store.html(for: key) { return .ready(html, fetched: false) }
        let html: String
        do {
            html = try await network.fetchHTML(from: url)
        } catch is CancellationError {
            return .stop
        } catch {
            let cause = FailureCause.from(error)
            if cause.kind == .connection { return .stop }
            return .failed(cause)
        }
        if let stage = key.parseFailure(html: html) { return .failed(.parse(stage)) }
        return .ready(html, fetched: true)
    }

    /// "pro-23" per chapter; [] when the passage is missing or its book has no code.
    private static func chapterNames(for entry: DevotionEntry) -> [String] {
        guard let passage = entry.passage, passage.chapter >= 1, passage.endChapter >= passage.chapter,
              let code = BibleBookCode.code(for: passage.book) else { return [] }
        return (passage.chapter...passage.endChapter).map { "\(code)-\($0)" }
    }
}
