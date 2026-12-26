//
//  DevotionTitleParser.swift
//  MorningDevotion
//

import Foundation

nonisolated enum DevotionTitleParser {
    private static let datePattern = try! NSRegularExpression(pattern: #"^(\d{4})/(\d{1,2})/(\d{1,2})/?"#)
    private static let weekdayPattern = try! NSRegularExpression(pattern: #"^\s*\(([^)]+)\)"#)
    private static let authorPattern = try! NSRegularExpression(pattern: #"^(.*)/\s*작성\s*:\s*(.*)$"#)
    private static let passagePattern = try! NSRegularExpression(pattern: #"^(.+?)\s+(\d+):(\d+)-(?:(\d+):)?(\d+)$"#)

    // "[ 고난주간 새벽기도회 | 2026.3.30(월) ] …"
    private static let bracketPattern = try! NSRegularExpression(
        pattern: #"^\[[^\]]*\|\s*(\d{4})\.(\d{1,2})\.(\d{1,2})\s*(\([^)]*\))?\s*\](.*)$"#)
    private static let gluedPassagePattern = try! NSRegularExpression(pattern: #"^([가-힣]+)(?=\d+:\d)"#)

    /// Returns nil only when the leading date can't be read.
    static func parse(_ title: String) -> DevotionEntry? {
        let trimmed = slashForm(title.trimmingCharacters(in: .whitespacesAndNewlines))
        let ns = trimmed as NSString

        guard let dm = datePattern.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
              let year = Int(ns.substring(with: dm.range(at: 1))),
              let month = Int(ns.substring(with: dm.range(at: 2))),
              let day = Int(ns.substring(with: dm.range(at: 3))),
              (1...12).contains(month), (1...31).contains(day)
        else { return nil }

        var rest = ns.substring(from: dm.range.location + dm.range.length)

        var weekday: String?
        let restNS = rest as NSString
        if let wm = weekdayPattern.firstMatch(in: rest, range: NSRange(location: 0, length: restNS.length)) {
            weekday = restNS.substring(with: wm.range(at: 1))
            rest = restNS.substring(from: wm.range.location + wm.range.length)
        }

        var author: String?
        let restNS2 = rest as NSString
        if let am = authorPattern.firstMatch(in: rest, range: NSRange(location: 0, length: restNS2.length)) {
            let a = restNS2.substring(with: am.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            author = a.isEmpty ? nil : a
            rest = restNS2.substring(with: am.range(at: 1))
        }

        let cleaned = rest
            .replacingOccurrences(of: "“", with: "")
            .replacingOccurrences(of: "”", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "~", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // "창세기37:1-11" → "창세기 37:1-11"
        let passageText = gluedPassagePattern.stringByReplacingMatches(
            in: cleaned, range: NSRange(location: 0, length: (cleaned as NSString).length), withTemplate: "$1 ")

        return DevotionEntry(
            date: DevotionDate(year: year, month: month, day: day),
            weekday: weekday,
            passageText: passageText,
            passage: parsePassage(passageText),
            author: author
        )
    }

    /// Text after a "[ … | date ]" head, without the sermon title and the leader:
    /// `빌립보서 1:1-11 "시작하신 이가..." | 인도 정한조` → `빌립보서 1:1-11`.
    static func bracketPassage(_ rest: String) -> String {
        let beforeBar = rest.prefix { $0 != "|" }.trimmingCharacters(in: .whitespacesAndNewlines)
        let beforeQuote = beforeBar.prefix { !"\"“”‘'".contains($0) }.trimmingCharacters(in: .whitespacesAndNewlines)
        // A leading quote wraps the passage itself; `parse` drops it.
        return beforeQuote.isEmpty ? beforeBar : beforeQuote
    }

    /// Rewrites a bracket title to the usual `2026/3/30(월) 창세기 37:1-11`; other titles are returned as is.
    private static func slashForm(_ title: String) -> String {
        let ns = title as NSString
        guard let m = bracketPattern.firstMatch(in: title, range: NSRange(location: 0, length: ns.length)) else {
            return title
        }
        let date = (1...3).map { ns.substring(with: m.range(at: $0)) }.joined(separator: "/")
        let weekday = m.range(at: 4).location == NSNotFound ? "" : ns.substring(with: m.range(at: 4))
        return "\(date)\(weekday) \(bracketPassage(ns.substring(with: m.range(at: 5))))"
    }

    private static func parsePassage(_ text: String) -> Passage? {
        let ns = text as NSString
        guard let m = passagePattern.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              let chapter = Int(ns.substring(with: m.range(at: 2))),
              let startVerse = Int(ns.substring(with: m.range(at: 3))),
              let endVerse = Int(ns.substring(with: m.range(at: 5)))
        else { return nil }
        let endChapterRange = m.range(at: 4)
        let endChapter = endChapterRange.location == NSNotFound
            ? chapter
            : (Int(ns.substring(with: endChapterRange)) ?? chapter)
        return Passage(
            book: ns.substring(with: m.range(at: 1)),
            chapter: chapter,
            startVerse: startVerse,
            endChapter: endChapter,
            endVerse: endVerse
        )
    }
}
