//
//  ProvisionExpiry.swift
//  MorningDevotion
//

#if DEBUG
import Foundation

nonisolated enum ProvisionExpiry {
    static let unknownText = "만료일을 알 수 없음"

    /// Slices bytes from the first "<?xml" to the first "</plist>" and reads "ExpirationDate".
    /// The whole file is never decoded as a string (the profile wraps the plist in binary CMS data).
    static func expirationDate(fromProvisionData data: Data) -> Date? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)),
              end.lowerBound >= start.lowerBound else { return nil }
        let slice = Data(data[start.lowerBound..<end.upperBound])
        guard let object = try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil),
              let dictionary = object as? [String: Any] else { return nil }
        return dictionary["ExpirationDate"] as? Date
    }

    static func read(bundle: Bundle) -> Date? {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return nil }
        return expirationDate(fromProvisionData: data)
    }

    static func daysLeft(expiration: Date, now: Date, calendar: Calendar) -> Int? {
        guard now < expiration else { return nil }
        return calendar.dateComponents([.day],
                                       from: calendar.startOfDay(for: now),
                                       to: calendar.startOfDay(for: expiration)).day
    }

    static func formatDateTime(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func label(expiration: Date?, now: Date, calendar: Calendar) -> String {
        guard let expiration else { return unknownText }
        let text = formatDateTime(expiration, calendar: calendar)
        guard let days = daysLeft(expiration: expiration, now: now, calendar: calendar) else {
            return "\(text) (만료됨)"
        }
        return "\(text) (D-\(days))"
    }
}
#endif
