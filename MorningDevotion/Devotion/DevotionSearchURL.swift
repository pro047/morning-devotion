//
//  DevotionSearchURL.swift
//  MorningDevotion
//

import Foundation

nonisolated enum DevotionSearchURL {
    /// Slashes in the date are intentionally not percent-encoded.
    static func string(date: DevotionDate) -> String {
        string(term: date.description)
    }

    private static func string(term: String) -> String {
        "https://100church.org/home/board.php?board=cast&config=6&category=6&search=\(term)&shwhere=subject"
    }

    static func url(date: DevotionDate) -> URL? {
        URL(string: string(date: date))
    }

    static func url(_ query: DevotionSearchQuery) -> URL? {
        URL(string: string(term: query.term))
    }
}

/// How a post title writes its date.
nonisolated enum DevotionDateStyle: String, CaseIterable, Sendable {
    case padded    // 2026/12/04
    case bare      // 2026/12/4, 2023/2/4
    case bareDay   // 2023/02/4
    case dotted    // 2026.3.30
}

/// One title search for one day. The site matches a part of the title and shows only 9 results,
/// so every style that could also match a longer day ("2026/12/1" → 12/19 … 12/10) ends with the "("
/// that follows the date in those titles.
nonisolated struct DevotionSearchQuery: Hashable, Sendable {
    let date: DevotionDate
    let style: DevotionDateStyle

    var term: String { Self.term(date, style) }

    /// Every distinct search for `date`, in the order they are tried.
    static func all(for date: DevotionDate) -> [DevotionSearchQuery] {
        DevotionDateStyle.allCases.filter { style in
            switch style {
            case .padded, .dotted: return true
            case .bare: return date.month < 10 || date.day < 10
            case .bareDay: return date.month < 10 && date.day < 10
            }
        }
        .map { DevotionSearchQuery(date: date, style: $0) }
    }

    init(date: DevotionDate, style: DevotionDateStyle) {
        self.date = date
        self.style = style
    }

    /// Strict inverse of `term`; anything `all(for:)` would not produce → nil.
    init?(term: String) {
        if let date = DevotionDate(storageString: term) {
            self.init(date: date, style: .padded)
            return
        }
        guard term.hasSuffix("(") else { return nil }
        let parts = term.dropLast().split(omittingEmptySubsequences: false) { $0 == "/" || $0 == "." }.map { Int($0) }
        guard parts.count == 3, let year = parts[0], let month = parts[1], let day = parts[2],
              (1...12).contains(month), (1...31).contains(day),
              let match = Self.all(for: DevotionDate(year: year, month: month, day: day)).first(where: { $0.term == term })
        else { return nil }
        self = match
    }

    private static func term(_ date: DevotionDate, _ style: DevotionDateStyle) -> String {
        switch style {
        case .padded: return date.description
        case .bare: return "\(date.year)/\(date.month)/\(date.day)("
        case .bareDay: return "\(date.year)/\(date.month < 10 ? "0" : "")\(date.month)/\(date.day)("
        case .dotted: return "\(date.year).\(date.month).\(date.day)("
        }
    }
}

nonisolated enum DevotionDaySearch {
    /// Tries each title style of `day` and stops at the first page where `match` finds an entry.
    /// Fetch errors and list-page parse failures (ParseStage) are thrown, never read as "no post that day".
    static func first(
        on day: DevotionDate,
        using fetcher: some DevotionHTMLFetching,
        match: ([DevotionEntry]) -> DevotionEntry?
    ) async throws -> DevotionEntry? {
        for query in DevotionSearchQuery.all(for: day) {
            guard let url = DevotionSearchURL.url(query) else { throw DevotionLoadError.invalidURL }
            let html = try await fetcher.fetchHTML(from: url)
            if let entry = match(try DevotionListParser.parsePage(fromHTML: html).get()) {
                return entry
            }
        }
        return nil
    }
}
