//
//  NextDevotionSearch.swift
//  MorningDevotion
//

import Foundation

nonisolated enum NextDevotionSearch {
    static let maxDays = 7

    /// Searches lastSeen+1 ... lastSeen+maxDays by date; the first day with an entry in lastSeen+1 ... that day wins.
    /// Fetch errors and list-page parse failures (ParseStage) are thrown and stop the loop.
    static func findNext(
        after lastSeen: DevotionDate,
        using fetcher: some DevotionHTMLFetching
    ) async throws -> DevotionEntry? {
        for offset in 1...maxDays {
            let day = lastSeen.addingDays(offset)
            let next = try await DevotionDaySearch.first(on: day, using: fetcher) {
                NextDevotionPicker.nextEntry(in: $0, after: lastSeen, through: day)
            }
            if let next { return next }
        }
        return nil
    }
}
