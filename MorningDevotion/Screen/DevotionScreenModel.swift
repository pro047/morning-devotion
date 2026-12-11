//
//  DevotionScreenModel.swift
//  MorningDevotion
//

import Foundation
import Observation

@MainActor @Observable
final class DevotionScreenModel {
    private(set) var state: DevotionScreenState = .loading

    private(set) var isFinished: Bool = false
    let testament: Testament
    private(set) var entry: DevotionEntry
    private(set) var isMoving: Bool = false
    private(set) var notice: String?
    private(set) var feedback: MoveFeedback?

    /// Read on every access so it follows both the shown entry and the stored progress.
    var isRead: Bool { store.storedProgress().isRead(entry.date, for: testament) }
    var showsFinishButton: Bool { !isRead && !isFinished }

    private let store: ReadingProgressStore
    private let fetcher: any DevotionHTMLFetching
    private let searcher: any YouTubeSearchFetching
    private let apiKey: String?
    private let failureLog: any FailureRecording

    init(
        testament: Testament,
        entry: DevotionEntry,
        store: ReadingProgressStore,
        fetcher: any DevotionHTMLFetching,
        searcher: any YouTubeSearchFetching,
        apiKey: String?,
        failureLog: any FailureRecording = NoFailureRecording()
    ) {
        self.testament = testament
        self.entry = entry
        self.store = store
        self.fetcher = fetcher
        self.searcher = searcher
        self.apiKey = apiKey
        self.failureLog = failureLog
    }

    func load() async {
        state = .loading
        state = await buildState(for: entry)
    }

    /// Fetches the article and video slot for `entry` without touching `state`.
    private func buildState(for entry: DevotionEntry) async -> DevotionScreenState {
        guard let no = entry.articleNo else {
            return articleFailure(.missingArticleNumber, for: entry)
        }
        guard let url = DevotionArticleURL.url(articleNo: no) else {
            return articleFailure(.invalidURL, for: entry)
        }
        let html: String
        do {
            html = try await fetcher.fetchHTML(from: url)
        } catch {
            return articleFailure(.from(error), for: entry)
        }
        let article: DevotionArticle
        switch DevotionArticleParser.parseResult(html: html) {
        case .success(let parsed): article = parsed
        case .failure(let stage): return articleFailure(.parse(stage), for: entry)
        }

        let slot = await videoSlot(for: entry)
        return .showing(DevotionScreenContent(testament: testament, entry: entry, article: article, video: slot))
    }

    private func articleFailure(_ cause: FailureCause, for entry: DevotionEntry) -> DevotionScreenState {
        failureLog.record(.article, cause, identifier: FailureIdentifier.article(entry))
        return .networkError(cause)
    }

    func retry() async {
        await load()
    }

    // MARK: Bible sheet (F-9)

    private(set) var bibleSheet: BibleSheetState = .closed
    /// One-slot cache keyed by the entry date it was loaded for.
    private var bibleCache: (date: DevotionDate, text: BiblePassageText)?

    /// Button shows while an article is on screen and the passage's book has a code.
    /// Independent of isMoving (same rule as showsCapsule).
    var showsBibleButton: Bool {
        guard case .showing = state, let passage = entry.passage else { return false }
        return BibleBookCode.code(for: passage.book) != nil
    }

    /// Never touches state, entry, notice, feedback or the store.
    func openBible() async {
        guard showsBibleButton, !isMoving, !bibleSheet.isPresented,
              let passage = entry.passage else { return }
        let date = entry.date
        let title = entry.passageText
        if let cache = bibleCache, cache.date == date {
            bibleSheet = .showing(cache.text)
            return
        }
        bibleSheet = .loading(title: title)
        let result = await BiblePassageLoader.loadResult(passage, title: title, using: fetcher)
        switch result {
        case .success(let text): bibleCache = (date, text)
        case .failure(let cause):
            failureLog.record(.bible, cause, identifier: FailureIdentifier.bible(passage, title: title))
        }
        // Drop a late result if the sheet was closed or the entry changed meanwhile.
        guard case .loading = bibleSheet, entry.date == date else { return }
        switch result {
        case .success(let text): bibleSheet = .showing(text)
        case .failure(let cause): bibleSheet = .failed(title: title, cause: cause)
        }
    }

    func closeBible() {
        bibleSheet = .closed
    }

    /// Shown while the confirmation action sheet is up. Only requestFinish sets it to true.
    private(set) var isConfirmingFinish: Bool = false

    /// Bottom capsule is shown only while an article is on screen (F-8 FR-1, FR-2).
    /// A move search keeps state .showing, so the capsule stays during moves (FR-3).
    var showsCapsule: Bool {
        if case .showing = state { return true }
        return false
    }

    /// Moving first, then finish (screen is .showing and unread), else dot.
    var capsuleCenter: CapsuleCenter {
        if isMoving { return .moving }
        if case .showing = state, showsFinishButton { return .finish }
        return .dot
    }

    /// Opens the confirmation only; never writes the store.
    func requestFinish() {
        guard capsuleCenter == .finish else { return }
        isConfirmingFinish = true
    }

    /// No guard on isConfirmingFinish: the binding may clear it before the button action runs.
    func confirmFinish() {
        isConfirmingFinish = false
        markSeen()
    }

    func cancelFinish() {
        isConfirmingFinish = false
    }

    func markSeen() {
        guard !isRead, !isFinished, !isMoving, case .showing = state else { return }
        store.markSeen(testament, date: entry.date)
        isFinished = true
    }

    /// Replaces the shown entry in place. A failed search keeps the current entry and state.
    func move(_ direction: MoveDirection) async {
        guard !isMoving, !isFinished else { return }
        switch state {
        case .showing, .networkError: break
        case .loading: return
        }
        isMoving = true
        notice = nil
        let outcome = await AdjacentDevotionSearch.move(direction, from: entry.date, using: fetcher)
        switch outcome {
        case .moved(let next):
            // Keep isMoving true and the current state until the new content is built.
            let built = await buildState(for: next)
            entry = next
            bibleSheet = .closed
            state = built
            isMoving = false
            var succeeded = false
            if case .showing = built { succeeded = true }
            recordFeedback(direction, succeeded: succeeded)
        case .notFound, .networkError:
            if case .networkError(let cause) = outcome {
                failureLog.record(.move, cause, identifier: FailureIdentifier.move(from: entry.date, direction))
            }
            isMoving = false
            notice = AdjacentDevotionSearch.message(for: outcome, direction: direction)
            recordFeedback(direction, succeeded: false)
        }
    }

    private func recordFeedback(_ direction: MoveDirection, succeeded: Bool) {
        let serial = (feedback?.serial ?? 0) + 1
        feedback = MoveFeedback(serial: serial, direction: direction, succeeded: succeeded)
    }

    func refreshIfStale() async {
        if case .networkError = state {
            await load()
        }
    }

    private func videoSlot(for entry: DevotionEntry) async -> VideoSlot {
        guard let key = apiKey, !key.isEmpty else { return .notFound }
        let result = await DevotionVideoFinder.findVideo(for: entry, apiKey: key, using: searcher)
        switch result {
        case .found(let id): return .video(id: id)
        case .notFound: return .notFound
        case .searchFailed(let cause):
            failureLog.record(.video, cause, identifier: FailureIdentifier.video(entry))
            return .networkError(cause)
        }
    }
}
