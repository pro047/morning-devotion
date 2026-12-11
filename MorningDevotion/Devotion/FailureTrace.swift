//
//  FailureTrace.swift
//  MorningDevotion
//

import Foundation
import os

/// Where the failure surfaced. rawValue doubles as the os.Logger category.
nonisolated enum FailureSurface: String, Codable, Sendable, CaseIterable {
    case main, move, article, video, bible

    var displayName: String {
        switch self {
        case .main: return "메인"
        case .move: return "이동"
        case .article: return "본문"
        case .video: return "영상"
        case .bible: return "성경"
        }
    }
}

/// Which parsing step gave up.
nonisolated enum ParseStage: String, Codable, Sendable, Error {
    case articleBodyDiv
    case articlePassageLabel
    case bibleNoVerses         // chapter page parsed to []
    case bibleVerseRange       // slice failed / endChapter < chapter
    case videoResponse         // search.list JSON
    case unspecified           // DevotionLoadError.unparseable
    case listTable             // list/search page has no <table id=mainIndexTable>
    case listTitles            // table and subjectColor links, but no title parsed

    var label: String {
        switch self {
        case .articleBodyDiv: return "본문 div 없음"
        case .articlePassageLabel: return "본문 라벨 없음"
        case .bibleNoVerses: return "절 없음"
        case .bibleVerseRange: return "절 범위 없음"
        case .videoResponse: return "응답 해석 실패"
        case .unspecified: return "단계 미상"
        case .listTable: return "목록 표 없음"
        case .listTitles: return "목록 제목 해석 실패"
        }
    }
}

nonisolated enum FailureCause: Equatable, Codable, Sendable, Error {
    case connection
    case httpStatus(Int)
    case notUTF8
    case parse(ParseStage)
    case missingArticleNumber
    case missingBookCode
    case invalidURL
    case unknown(typeName: String)

    static func from(_ error: any Error) -> FailureCause {
        // Cast, not type name: a bridged URLError reports its type as NSError.
        if error is URLError { return .connection }
        if let load = error as? DevotionLoadError {
            switch load {
            case .badStatus(let status): return .httpStatus(status)
            case .notUTF8: return .notUTF8
            case .missingArticleNumber: return .missingArticleNumber
            case .invalidURL: return .invalidURL
            case .unparseable: return .parse(.unspecified)
            }
        }
        if let search = error as? YouTubeSearchError {
            switch search {
            case .badStatus(let status): return .httpStatus(status)
            }
        }
        if error is DecodingError { return .parse(.videoResponse) }
        if let stage = error as? ParseStage { return .parse(stage) }
        // Type name only: an error description may carry a URL with the API key.
        return .unknown(typeName: String(describing: type(of: error)))
    }

    var kind: FailureKind {
        switch self {
        case .connection: return .connection
        case .httpStatus(let status): return .response(status: status)
        case .notUTF8, .parse, .missingArticleNumber, .missingBookCode, .invalidURL, .unknown:
            return .unreadable
        }
    }

    var label: String {
        switch self {
        case .connection: return "요청 실패"
        case .httpStatus(let status): return "HTTP \(status)"
        case .notUTF8: return "UTF-8 아님"
        case .parse(let stage): return "파싱 실패 · \(stage.label)"
        case .missingArticleNumber: return "글 번호 없음"
        case .missingBookCode: return "책 코드 없음"
        case .invalidURL: return "URL 만들기 실패"
        case .unknown(let typeName): return "알 수 없는 오류 (\(typeName))"
        }
    }
}

nonisolated enum FailureKind: Equatable, Sendable {
    case connection
    case response(status: Int)
    case unreadable
}

/// On-screen copy per cause kind and screen (F-11 US-4).
nonisolated enum FailureMessage {
    static func text(_ kind: FailureKind, on surface: FailureSurface) -> String {
        switch kind {
        case .connection:
            return "인터넷 연결을 확인해 주세요"
        case .response(let status):
            let server: String
            switch surface {
            case .main, .move, .article: server = "교회 홈페이지가"
            case .video: server = "유튜브 검색이"
            case .bible: server = "성경 사이트가"
            }
            return "\(server) 응답하지 않아요 (HTTP \(status))"
        case .unreadable:
            switch surface {
            case .main, .move: return "묵상 목록을 읽지 못했어요"
            case .article: return "이 묵상 글을 읽지 못했어요"
            case .video: return "영상 검색 결과를 읽지 못했어요"
            case .bible: return "성경 본문을 읽지 못했어요"
            }
        }
    }
}

/// Built only from entry / passage values — never a URL, HTML or error text.
nonisolated enum FailureIdentifier {
    static func main(after lastSeen: DevotionDate) -> String {
        "after=\(lastSeen)"
    }

    static func move(from date: DevotionDate, _ direction: MoveDirection) -> String {
        "from=\(date) \(direction == .next ? "next" : "previous")"
    }

    static func reveal(on date: DevotionDate) -> String {
        "on=\(date)"
    }

    static func article(_ entry: DevotionEntry) -> String {
        let no = entry.articleNo.map { String($0) } ?? "-"
        return "no=\(no) \(entry.date) \(entry.passageText)"
    }

    static func video(_ entry: DevotionEntry) -> String {
        "\(entry.date) \(entry.passageText)"
    }

    static func bible(_ passage: Passage, title: String) -> String {
        guard let code = BibleBookCode.code(for: passage.book) else {
            return "book=\(passage.book) \(title)"
        }
        let chapters = passage.endChapter == passage.chapter
            ? "\(passage.chapter)"
            : "\(passage.chapter)-\(passage.endChapter)"
        return "\(code) \(chapters) \(title)"
    }
}

nonisolated struct FailureRecord: Equatable, Codable, Sendable {
    let date: Date
    let surface: FailureSurface
    let cause: FailureCause
    let identifier: String

    var logLine: String { "\(cause.label) · \(identifier)" }

    /// Settings row, in `calendar`'s time zone.
    func line(calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let two = { (value: Int?) in String(format: "%02d", value ?? 0) }
        let stamp = "\(two(parts.month))/\(two(parts.day)) \(two(parts.hour)):\(two(parts.minute))"
        return "\(stamp) · \(surface.displayName) · \(logLine)"
    }
}

/// Injection point. Called from @MainActor models.
nonisolated protocol FailureRecording {
    func record(_ surface: FailureSurface, _ cause: FailureCause, identifier: String)
}

/// Default for call sites that do not care (tests, previews).
nonisolated struct NoFailureRecording: FailureRecording {
    func record(_ surface: FailureSurface, _ cause: FailureCause, identifier: String) {}
}

/// UserDefaults-backed log, plus one os.Logger error line per record.
nonisolated final class FailureLogStore: FailureRecording {
    static let key = "failureLog.records"         // JSON-encoded [FailureRecord], oldest first
    static let capacity = 20
    static let subsystem = "com.pro047.morningdevotion"

    private let defaults: UserDefaults
    private let now: () -> Date

    init(defaults: UserDefaults, now: @escaping () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
    }

    func record(_ surface: FailureSurface, _ cause: FailureCause, identifier: String) {
        let item = FailureRecord(date: now(), surface: surface, cause: cause, identifier: identifier)
        let records = Array((stored() + [item]).suffix(Self.capacity))
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.key)
        }
        Logger(subsystem: Self.subsystem, category: surface.rawValue)
            .error("\(item.logLine, privacy: .public)")
    }

    /// Newest first. Missing or undecodable data → [].
    func recent() -> [FailureRecord] {
        stored().reversed()
    }

    private func stored() -> [FailureRecord] {
        guard let data = defaults.data(forKey: Self.key),
              let records = try? JSONDecoder().decode([FailureRecord].self, from: data) else { return [] }
        return records
    }
}

/// Settings "최근 실패" section.
nonisolated enum FailureHistory {
    static let title = "최근 실패"
    static let emptyText = "실패 기록 없음"

    /// Same order as given.
    static func lines(_ records: [FailureRecord], calendar: Calendar) -> [String] {
        records.map { $0.line(calendar: calendar) }
    }
}
