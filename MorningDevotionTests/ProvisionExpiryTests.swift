//
//  ProvisionExpiryTests.swift
//  MorningDevotionTests
//

#if DEBUG
import Foundation
import Testing
@testable import MorningDevotion

@MainActor
struct ProvisionExpiryTests {

    // MARK: - Helpers

    private static func seoul() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return calendar
    }

    private static func utc() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private static func date(_ calendar: Calendar, _ y: Int, _ m: Int, _ d: Int,
                             _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi, second: s))!
    }

    /// 2026-12-07T01:34:19Z (= Seoul 2026-12-07 10:34:19).
    private static let exp = date(utc(), 2026, 12, 7, 1, 34, 19)

    private static func seoulAt(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int = 0) -> Date {
        date(seoul(), y, m, d, h, mi, s)
    }

    private static let xmlHeader =
        #"<?xml version="1.0" encoding="UTF-8"?>"# + "\n" +
        #"<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">"# + "\n"

    /// Full XML plist with the given dict body.
    private static func plist(dictBody: String) -> String {
        xmlHeader + #"<plist version="1.0">"# + "\n<dict>\n" + dictBody + "</dict>\n</plist>\n"
    }

    private static let expDict =
        "<key>CreationDate</key>\n<date>2026-11-30T01:34:19Z</date>\n" +
        "<key>ExpirationDate</key>\n<date>2026-12-07T01:34:19Z</date>\n" +
        "<key>TimeToLive</key>\n<integer>7</integer>\n"

    /// 62 bytes of CMS-like binary prefix (contains 0x30 0x82 and 0xFF, no "<?xml").
    private static let binaryPrefix: Data = {
        var bytes: [UInt8] = [0x30, 0x82, 0x2F, 0xFF, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D]
        while bytes.count < 62 { bytes.append(UInt8((bytes.count * 37) % 256) | 0x80) }
        return Data(bytes)
    }()

    /// 4044 bytes of signature-like trailing binary (no "</plist>").
    private static let binarySuffix: Data = {
        Data((0..<4044).map { UInt8(($0 * 11) % 128) | 0x80 })
    }()

    private static func utf8(_ s: String) -> Data { Data(s.utf8) }

    // MARK: - AC-1 expiration date from provision bytes

    // AC-1: binary prefix (62B) + XML plist + binary suffix (4044B) → exp
    @Test func ac1_wrappedPlistGivesExpirationDate() {
        var data = Self.binaryPrefix
        data.append(Self.utf8(Self.plist(dictBody: Self.expDict)))
        data.append(Self.binarySuffix)
        #expect(Self.binaryPrefix.count == 62)
        #expect(Self.binarySuffix.count == 4044)
        #expect(String(data: data, encoding: .utf8) == nil)  // whole file is not valid UTF-8
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: data) == Self.exp)
    }

    // AC-1: bare plist with no prefix/suffix → exp
    @Test func ac1_barePlistGivesExpirationDate() {
        let data = Self.utf8(Self.plist(dictBody: Self.expDict))
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: data) == Self.exp)
    }

    // AC-1 boundary: ExpirationDate is read, not CreationDate (keys in a different order)
    @Test func ac1_readsExpirationNotCreation() {
        let body = "<key>ExpirationDate</key>\n<date>2026-12-07T01:34:19Z</date>\n" +
                   "<key>CreationDate</key>\n<date>2026-11-30T01:34:19Z</date>\n"
        var data = Self.binaryPrefix
        data.append(Self.utf8(Self.plist(dictBody: body)))
        data.append(Self.binarySuffix)
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: data) == Self.exp)
    }

    // MARK: - AC-2 expiration date nil cases

    // AC-2: empty data → nil
    @Test func ac2_emptyDataIsNil() {
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: Data()) == nil)
    }

    // AC-2: no "<?xml" marker → nil (even though the rest is a parseable plist)
    @Test func ac2_missingXMLStartIsNil() {
        let noHeader = #"<plist version="1.0">"# + "\n<dict>\n" + Self.expDict + "</dict>\n</plist>\n"
        var data = Self.binaryPrefix
        data.append(Self.utf8(noHeader))
        data.append(Self.binarySuffix)
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: data) == nil)
    }

    // AC-2: no "</plist>" marker → nil
    @Test func ac2_missingPlistEndIsNil() {
        let truncated = Self.xmlHeader + #"<plist version="1.0">"# + "\n<dict>\n" + Self.expDict + "</dict>\n"
        var data = Self.binaryPrefix
        data.append(Self.utf8(truncated))
        data.append(Self.binarySuffix)
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: data) == nil)
    }

    // AC-2: "</plist>" before "<?xml" → nil
    @Test func ac2_endBeforeStartIsNil() {
        let afterHeader = Self.xmlHeader + #"<plist version="1.0">"# + "\n<dict>\n" + Self.expDict + "</dict>\n"
        var data = Self.utf8("</plist>")
        data.append(Self.binaryPrefix)
        data.append(Self.utf8(afterHeader))
        data.append(Self.binarySuffix)
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: data) == nil)
    }

    // AC-2: sliced XML is not a plist → nil
    @Test func ac2_sliceNotPlistIsNil() {
        var data = Self.binaryPrefix
        data.append(Self.utf8(#"<?xml version="1.0"?><garbage><unclosed></plist>"#))
        data.append(Self.binarySuffix)
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: data) == nil)
    }

    // AC-2: ExpirationDate key missing → nil
    @Test func ac2_missingExpirationKeyIsNil() {
        let body = "<key>CreationDate</key>\n<date>2026-11-30T01:34:19Z</date>\n"
        let data = Self.utf8(Self.plist(dictBody: body))
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: data) == nil)
    }

    // AC-2: ExpirationDate is a <string>, not a <date> → nil
    @Test func ac2_expirationAsStringIsNil() {
        let body = "<key>ExpirationDate</key>\n<string>2026-12-07T01:34:19Z</string>\n"
        let data = Self.utf8(Self.plist(dictBody: body))
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: data) == nil)
    }

    // AC-2 boundary: root is an array, not a dictionary → nil
    @Test func ac2_arrayRootIsNil() {
        let text = Self.xmlHeader + #"<plist version="1.0">"# +
            "\n<array>\n<date>2026-12-07T01:34:19Z</date>\n</array>\n</plist>\n"
        #expect(ProvisionExpiry.expirationDate(fromProvisionData: Self.utf8(text)) == nil)
    }

    // AC-2 boundary: simulator test host bundle has no embedded.mobileprovision → nil
    @Test func ac2_bundleWithoutProfileIsNil() {
        #expect(ProvisionExpiry.read(bundle: Bundle(for: BundleToken.self)) == nil)
    }

    // MARK: - AC-3 days left

    // AC-3: calendar-day difference in Seoul, nil from the expiration instant on
    @Test func ac3_daysLeftInSeoul() {
        let cal = Self.seoul()
        #expect(ProvisionExpiry.daysLeft(expiration: Self.exp, now: Self.seoulAt(2026, 11, 30, 9, 0), calendar: cal) == 7)
        #expect(ProvisionExpiry.daysLeft(expiration: Self.exp, now: Self.seoulAt(2026, 12, 6, 23, 59), calendar: cal) == 1)
        #expect(ProvisionExpiry.daysLeft(expiration: Self.exp, now: Self.seoulAt(2026, 12, 7, 0, 0), calendar: cal) == 0)
        #expect(ProvisionExpiry.daysLeft(expiration: Self.exp, now: Self.seoulAt(2026, 12, 7, 10, 34, 18), calendar: cal) == 0)
        #expect(ProvisionExpiry.daysLeft(expiration: Self.exp, now: Self.seoulAt(2026, 12, 7, 10, 34, 19), calendar: cal) == nil)
        #expect(ProvisionExpiry.daysLeft(expiration: Self.exp, now: Self.seoulAt(2026, 12, 7, 11, 0), calendar: cal) == nil)
    }

    // AC-3 boundary: day boundary follows calendar.timeZone (UTC 2026-12-06 23:59 is Seoul 12-07 08:59)
    @Test func ac3_daysLeftFollowsCalendarTimeZone() {
        let now = Self.date(Self.utc(), 2026, 12, 6, 23, 59)
        #expect(ProvisionExpiry.daysLeft(expiration: Self.exp, now: now, calendar: Self.utc()) == 1)
        #expect(ProvisionExpiry.daysLeft(expiration: Self.exp, now: now, calendar: Self.seoul()) == 0)
    }

    // MARK: - AC-4 label

    // AC-4: nil / D-n / expired labels
    @Test func ac4_labels() {
        let cal = Self.seoul()
        #expect(ProvisionExpiry.unknownText == "만료일을 알 수 없음")
        #expect(ProvisionExpiry.label(expiration: nil, now: Self.seoulAt(2026, 11, 30, 9, 0), calendar: cal) == "만료일을 알 수 없음")
        #expect(ProvisionExpiry.label(expiration: Self.exp, now: Self.seoulAt(2026, 11, 30, 9, 0), calendar: cal) == "2026-12-07 10:34 (D-7)")
        #expect(ProvisionExpiry.label(expiration: Self.exp, now: Self.seoulAt(2026, 12, 7, 11, 0), calendar: cal) == "2026-12-07 10:34 (만료됨)")
    }

    // AC-4 boundary: expiration day before the instant → D-0; at the instant → 만료됨
    @Test func ac4_labelOnExpirationDay() {
        let cal = Self.seoul()
        #expect(ProvisionExpiry.label(expiration: Self.exp, now: Self.seoulAt(2026, 12, 7, 0, 0), calendar: cal) == "2026-12-07 10:34 (D-0)")
        #expect(ProvisionExpiry.label(expiration: Self.exp, now: Self.exp, calendar: cal) == "2026-12-07 10:34 (만료됨)")
    }

    // AC-4 boundary: formatDateTime uses calendar.timeZone, zero-padded
    @Test func ac4_formatDateTime() {
        #expect(ProvisionExpiry.formatDateTime(Self.exp, calendar: Self.seoul()) == "2026-12-07 10:34")
        #expect(ProvisionExpiry.formatDateTime(Self.exp, calendar: Self.utc()) == "2026-12-07 01:34")
        #expect(ProvisionExpiry.formatDateTime(Self.date(Self.seoul(), 2026, 1, 2, 3, 4), calendar: Self.seoul()) == "2026-01-02 03:04")
    }
}

/// Anchor class to locate the test bundle (no embedded.mobileprovision inside).
private final class BundleToken {}
#endif
