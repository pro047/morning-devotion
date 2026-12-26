//
//  BiblePassageLoader.swift
//  MorningDevotion
//

import Foundation

nonisolated struct BibleVerse: Equatable, Sendable {
    let number: Int
    /// Same as `number` unless the site groups verses ("4-5").
    let endNumber: Int
    let text: String

    init(number: Int, endNumber: Int? = nil, text: String) {
        self.number = number
        self.endNumber = endNumber ?? number
        self.text = text
    }

    /// "4", or "4-5" for a group.
    var label: String { endNumber == number ? "\(number)" : "\(number)-\(endNumber)" }
}

nonisolated struct BibleChapterSection: Equatable, Sendable {
    let chapter: Int
    let verses: [BibleVerse]
}

nonisolated struct BiblePassageText: Equatable, Sendable {
    /// Same string as the devotion header, e.g. "잠언 23:24-35".
    let title: String
    /// One per chapter, in order (chapter … endChapter).
    let sections: [BibleChapterSection]

    /// True for every section after the first (view shows "<n>장" before it).
    func showsChapterHeader(at index: Int) -> Bool {
        index > 0
    }
}

nonisolated enum BiblePassageSlicer {
    /// Pure. `chapters[c]` = parsed verses of chapter c. nil on any failed rule.
    static func slice(_ passage: Passage, chapters: [Int: [BibleVerse]]) -> [BibleChapterSection]? {
        guard passage.endChapter >= passage.chapter else { return nil }
        var sections: [BibleChapterSection] = []
        for c in passage.chapter...passage.endChapter {
            guard let page = chapters[c], !page.isEmpty else { return nil }
            // Two independent conditions: a middle chapter is whole (1…max).
            let lo = c == passage.chapter ? passage.startVerse : 1
            let hi = c == passage.endChapter ? passage.endVerse : (page.map(\.endNumber).max() ?? 0)
            // A group that overlaps the range is kept whole.
            let picked = page.filter { $0.endNumber >= lo && $0.number <= hi }
            guard let first = picked.first, let last = picked.last else { return nil }
            if c == passage.chapter && first.number > passage.startVerse { return nil }
            if c == passage.endChapter && last.endNumber < passage.endVerse { return nil }
            sections.append(BibleChapterSection(chapter: c, verses: picked))
        }
        return sections
    }
}

nonisolated enum BiblePassageLoader {
    /// nil on any failure; see `loadResult`.
    static func load(_ passage: Passage, title: String,
                     using fetcher: some DevotionHTMLFetching) async -> BiblePassageText? {
        try? await loadResult(passage, title: title, using: fetcher).get()
    }

    /// Requests chapter … endChapter in ascending order, one at a time, and stops at the first failed request.
    static func loadResult(_ passage: Passage, title: String,
                           using fetcher: some DevotionHTMLFetching) async -> Result<BiblePassageText, FailureCause> {
        guard let code = BibleBookCode.code(for: passage.book) else { return .failure(.missingBookCode) }
        guard passage.endChapter >= passage.chapter else { return .failure(.parse(.bibleVerseRange)) }
        var chapters: [Int: [BibleVerse]] = [:]
        for c in passage.chapter...passage.endChapter {
            guard let url = BiblePassageURL.url(bookCode: code, chapter: c) else { return .failure(.invalidURL) }
            do {
                let html = try await fetcher.fetchHTML(from: url)
                chapters[c] = BibleChapterParser.parse(html: html)
            } catch {
                return .failure(.from(error))
            }
        }
        guard !chapters.values.contains(where: \.isEmpty) else { return .failure(.parse(.bibleNoVerses)) }
        guard let sections = BiblePassageSlicer.slice(passage, chapters: chapters) else {
            return .failure(.parse(.bibleVerseRange))
        }
        return .success(BiblePassageText(title: title, sections: sections))
    }
}
