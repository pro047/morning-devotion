//
//  ResignSettingsModel.swift
//  MorningDevotion
//

#if DEBUG
import Foundation
import Observation

@Observable @MainActor
final class ResignSettingsModel {
    private let expiration: Date?
    private let client: ResignClient
    private let calendar: Calendar
    private let now: () -> Date

    private(set) var statusText: String?
    private(set) var resignMessage: String?
    private(set) var isSending = false

    init(expiration: Date?, client: ResignClient, calendar: Calendar, now: @escaping () -> Date) {
        self.expiration = expiration
        self.client = client
        self.calendar = calendar
        self.now = now
    }

    var expiryText: String {
        ProvisionExpiry.label(expiration: expiration, now: now(), calendar: calendar)
    }

    func loadStatus() async {
        statusText = ResignStatusText.text(for: await client.fetchStatus(), calendar: calendar)
    }

    func resign() async {
        guard !isSending else { return }
        isSending = true
        let outcome = await client.startResign()
        resignMessage = outcome.message
        isSending = false
    }
}
#endif
