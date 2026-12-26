//
//  SeenDevotionSearch.swift
//  MorningDevotion
//

import Foundation

nonisolated enum SeenDevotionSearch {
    /// Searches `date` in every title style; returns the first entry (list order) whose date == `date`, else nil.
    /// Fetch errors and list-page parse failures (ParseStage) are thrown.
    static func find(
        on date: DevotionDate,
        using fetcher: some DevotionHTMLFetching
    ) async throws -> DevotionEntry? {
        try await DevotionDaySearch.first(on: date, using: fetcher) { entry(in: $0, on: date) }
    }

    /// First entry in `entries` whose date equals `date`.
    static func entry(in entries: [DevotionEntry], on date: DevotionDate) -> DevotionEntry? {
        entries.first { $0.date == date }
    }
}
