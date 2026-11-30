//
//  ResignLaunch.swift
//  MorningDevotion
//

#if DEBUG
import BackgroundTasks
import Foundation
import UserNotifications

enum ResignLaunch {
    static func makeSettingsModel() -> ResignSettingsModel {
        ResignSettingsModel(expiration: ProvisionExpiry.read(bundle: .main),
                            client: makeClient(),
                            calendar: .current,
                            now: { Date() })
    }

    /// ContentView .task: ask for notification permission, re-plan reminders, queue the next refresh.
    static func onAppLaunch() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        await ExpiryReminderScheduler.reschedule(expiration: ProvisionExpiry.read(bundle: .main),
                                                 now: Date(), calendar: .current,
                                                 center: UserNotificationReminderCenter())
        scheduleNextRefresh()
    }

    /// MyApp .backgroundTask(.appRefresh): one status check, then queue the next one.
    static func handleBackgroundRefresh() async {
        await ResignStatusRefresh.run(client: makeClient(),
                                      store: FailureAlertStore(defaults: .standard),
                                      center: UserNotificationReminderCenter())
        scheduleNextRefresh()
    }

    static func scheduleNextRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: ResignStatusRefresh.taskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: ResignStatusRefresh.interval)
        try? BGTaskScheduler.shared.submit(request)
    }

    private static func makeClient() -> ResignClient {
        ResignClient(config: ResignConfig.read(from: Bundle.main.infoDictionary),
                     transport: URLSessionResignTransport())
    }
}
#endif
