//
//  AdjacentDevotionSearch.swift
//  MorningDevotion
//

import Foundation

nonisolated enum MoveDirection: Equatable, Sendable {
    case previous
    case next
}

nonisolated enum MoveOutcome: Equatable, Sendable {
    case moved(DevotionEntry)
    case notFound
    case networkError(FailureCause)
}

nonisolated enum AdjacentDevotionSearch {
    /// Same window as NextDevotionSearch.maxDays.
    static let maxDays = NextDevotionSearch.maxDays

    /// Latest entry with date < `date` (>= `first` when given). Ties keep the first in `entries` order.
    /// Mirror of NextDevotionPicker.nextEntry(in:after:through:).
    static func previousEntry(
        in entries: [DevotionEntry], before date: DevotionDate, from first: DevotionDate? = nil
    ) -> DevotionEntry? {
        var best: DevotionEntry?
        for entry in entries where entry.date < date {
            if let first, entry.date < first { continue }
            if let current = best, entry.date <= current.date { continue }
            best = entry
        }
        return best
    }

    /// Searches date-1 ... date-maxDays by date; the first day with an entry in that day ... date-1 wins.
    /// Fetch errors and list-page parse failures (ParseStage) are thrown and stop the loop.
    static func findPrevious(
        before date: DevotionDate,
        using fetcher: some DevotionHTMLFetching
    ) async throws -> DevotionEntry? {
        for offset in 1...maxDays {
            let day = date.addingDays(-offset)
            let previous = try await DevotionDaySearch.first(on: day, using: fetcher) {
                previousEntry(in: $0, before: date, from: day)
            }
            if let previous { return previous }
        }
        return nil
    }

    /// Never throws: nil → .notFound, any thrown error → .networkError(cause).
    static func move(
        _ direction: MoveDirection,
        from date: DevotionDate,
        using fetcher: some DevotionHTMLFetching
    ) async -> MoveOutcome {
        do {
            let found: DevotionEntry?
            switch direction {
            case .next: found = try await NextDevotionSearch.findNext(after: date, using: fetcher)
            case .previous: found = try await findPrevious(before: date, using: fetcher)
            }
            guard let entry = found else { return .notFound }
            return .moved(entry)
        } catch {
            return .networkError(.from(error))
        }
    }

    static func message(for outcome: MoveOutcome, direction: MoveDirection) -> String? {
        switch outcome {
        case .moved:
            return nil
        case .notFound:
            return direction == .previous ? "이전 묵상을 찾지 못했습니다" : "다음 묵상을 찾지 못했습니다"
        case .networkError(let cause):
            return FailureMessage.text(cause.kind, on: .move)
        }
    }
}
