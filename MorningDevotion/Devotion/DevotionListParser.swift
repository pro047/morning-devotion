//
//  DevotionListParser.swift
//  MorningDevotion
//

import Foundation

nonisolated struct DevotionListLink: Equatable, Sendable {
    let title: String
    let articleNo: Int?
}

nonisolated enum DevotionListParser {
    private static let titlePattern = try! NSRegularExpression(
        pattern: #"class=["']?subjectColor["']?[^>]*>([^<]*)"#
    )

    private static let noPattern = try! NSRegularExpression(pattern: #"(?<=[?&;])no=(\d+)"#)

    // The id of a <table> tag, not a bare substring: the page's <style> also names #mainIndexTable.
    // \s and the lookahead keep data-id= and mainIndexTable-old from matching.
    private static let listTablePattern = try! NSRegularExpression(
        pattern: #"<table\b[^>]*\sid\s*=\s*["']?mainIndexTable(?=["'\s/>])"#,
        options: .caseInsensitive
    )

    /// One element per subjectColor match, document order.
    static func extractLinks(fromHTML html: String) -> [DevotionListLink] {
        let ns = html as NSString
        let matches = titlePattern.matches(in: html, range: NSRange(location: 0, length: ns.length))
        return matches.map { m in
            let titleRange = m.range(at: 1)
            let title = decodeEntities(ns.substring(with: titleRange))
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Opening tag = nearest "<" before the match, up to the ">" before the title.
            let lt = ns.range(of: "<", options: .backwards, range: NSRange(location: 0, length: m.range.location))
            let tagStart = lt.location == NSNotFound ? 0 : lt.location
            let tag = ns.substring(with: NSRange(location: tagStart, length: titleRange.location - tagStart))

            let tagNS = tag as NSString
            var articleNo: Int?
            if let nm = noPattern.firstMatch(in: tag, range: NSRange(location: 0, length: tagNS.length)) {
                articleNo = Int(tagNS.substring(with: nm.range(at: 1)))
            }
            return DevotionListLink(title: title, articleNo: articleNo)
        }
    }

    static func extractTitles(fromHTML html: String) -> [String] {
        extractLinks(fromHTML: html).map(\.title)
    }

    static func parseEntries(fromHTML html: String) -> [DevotionEntry] {
        entries(from: extractLinks(fromHTML: html))
    }

    /// Like parseEntries, but tells an unreadable list/search page apart from one with no results.
    static func parsePage(fromHTML html: String) -> Result<[DevotionEntry], ParseStage> {
        let range = NSRange(location: 0, length: (html as NSString).length)
        guard listTablePattern.firstMatch(in: html, range: range) != nil else {
            return .failure(.listTable)
        }
        let links = extractLinks(fromHTML: html)
        let parsed = entries(from: links)
        if parsed.isEmpty && !links.isEmpty { return .failure(.listTitles) }
        return .success(parsed)
    }

    private static func entries(from links: [DevotionListLink]) -> [DevotionEntry] {
        links.compactMap { link in
            guard var entry = DevotionTitleParser.parse(link.title) else { return nil }
            entry.articleNo = link.articleNo
            return entry
        }
    }

    private static let named: [String: String] = [
        "nbsp": "\u{00A0}", "amp": "&", "quot": "\"", "lt": "<", "gt": ">",
    ]

    /// Single pass, so "&amp;#58;" decodes to "&#58;" and not further.
    static func decodeEntities(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "&", let semi = s[i...].firstIndex(of: ";"),
               s.distance(from: i, to: semi) <= 10,
               let decoded = decodeOne(String(s[s.index(after: i)..<semi])) {
                out += decoded
                i = s.index(after: semi)
            } else {
                out.append(c)
                i = s.index(after: i)
            }
        }
        return out
    }

    private static func decodeOne(_ body: String) -> String? {
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let code: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                code = UInt32(digits.dropFirst(), radix: 16)
            } else {
                code = UInt32(digits, radix: 10)
            }
            guard let code, let scalar = Unicode.Scalar(code) else { return nil }
            return String(Character(scalar))
        }
        return named[body]
    }
}
