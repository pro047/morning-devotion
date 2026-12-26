//
//  NextDevotionPicker.swift
//  MorningDevotion
//

import Foundation

nonisolated enum NextDevotionPicker {
    static func testament(at now: Date, calendar: Calendar) -> Testament {
        calendar.component(.hour, from: now) < 12 ? .oldTestament : .newTestament
    }

    /// Earliest entry with lastSeen < date (<= `last` when given). Ties keep the first in `entries` order.
    /// A day search passes its own day as `last`: a later entry on the page may hide unsearched days in between.
    static func nextEntry(
        in entries: [DevotionEntry], after lastSeen: DevotionDate, through last: DevotionDate? = nil
    ) -> DevotionEntry? {
        var best: DevotionEntry?
        for entry in entries where entry.date > lastSeen {
            if let last, entry.date > last { continue }
            if let current = best, current.date <= entry.date { continue }
            best = entry
        }
        return best
    }

    static func pick(
        listHTML: String,
        progress: ReadingProgress,
        now: Date,
        calendar: Calendar
    ) -> NextDevotionPick {
        let testament = testament(at: now, calendar: calendar)
        let entries = DevotionListParser.parseEntries(fromHTML: listHTML)
        return NextDevotionPick(
            testament: testament,
            entry: nextEntry(in: entries, after: progress.lastSeen(for: testament))
        )
    }
}
