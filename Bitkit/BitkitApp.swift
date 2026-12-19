import SwiftUI

// MARK: - Quick Action Notification

/// Communication bridge between delegates and SwiftUI views
extension Notification.Name {
    static let quickActionSelected = Notification.Name("quickActionSelected")
    static let deepLinkReceived = Notification.Name("deepLinkReceived")
}

class AppDelegate: NSObject, UIApplicationDelegate {
    // MARK: - App Launch

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool
    {
        BackgroundTime.beginTask = { name, expiration in
            UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expiration)
        }
        BackgroundTime.endTask = { UIApplication.shared.endBackgroundTask($0) }
        UNUserNotificationCenter.current().delegate = self
        SparkExitManager.registerBackgroundTask()
        Self.removeLegacyPaykitNotifications(from: .current())

        // Check notification authorization status at launch and re-register with APN if granted
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            if settings.authorizationStatus == .authorized {
                DispatchQueue.main.async {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            }
        }

        return true
    }

    // MARK: - Scene Configuration

    /// Required for SwiftUI apps to handle quick actions
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }

    func application(
        _ application: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        DeepLinkRouter.shared.forward(url)
        return true
    }

    // MARK: - App Termination

    func applicationWillTerminate(_ application: UIApplication) {
        try? StateLocker.unlock(.lightning)
        // A Jade left holding a link when the process ends can drop its Bluetooth bond.
        JadeTransport.shared.releaseAllImmediately()
    }
}

// MARK: - Push Notifications

extension AppDelegate: UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
        PushNotificationManager.shared.updateDeviceToken(token)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Logger.error("🔔 AppDelegate: didFailToRegisterForRemoteNotificationsWithError: \(error)")
    }

    /// Background pushes (`content-available`), which carry most wakes. The completion handler is always called, within
    /// the 30 seconds iOS allows.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        // A Paykit wake carries nothing to handle here: an open app's feed reads at once. In the background it waits for
        // the app to open, as the extension shows the relay's alert (no Paykit wallet runs outside the app yet).
        if PaykitWakePush.isWake(identifier: nil, userInfo: userInfo) {
            if application.applicationState == .active {
                PaykitFeedNudge.shared.nudge()
            }
            completionHandler(.noData)
            return
        }
        let pushJson = WakePush.json(from: userInfo)
        Task { @MainActor in
            let result = await WakeManager.shared.handleBackgroundPush(pushJson: pushJson)
            completionHandler(result)
        }
    }

    /// Notifications 3.2.0's Paykit v0.1 scheduled or showed, its subscription reminders and allowance notices: iOS keeps
    /// them across the update, and a tap on one would open a payment that no longer exists. A v0.1 reminder's id names its
    /// identity, counterparty and request separated by `|`; Paykit v0.2's reminders share the prefix but not that.
    static func legacyPaykitNotificationIds(_ ids: [String]) -> [String] {
        ids.filter { $0.hasPrefix("paykit-allowance-") || $0.hasPrefix("paykit-subscription-") && $0.contains("|") }
    }

    private static func removeLegacyPaykitNotifications(from center: UNUserNotificationCenter) {
        center.getPendingNotificationRequests { requests in
            center.removePendingNotificationRequests(withIdentifiers: legacyPaykitNotificationIds(requests.map(\.identifier)))
        }
        center.getDeliveredNotifications { notifications in
            center.removeDeliveredNotifications(withIdentifiers: legacyPaykitNotificationIds(notifications.map(\.request.identifier)))
        }
    }

    /// Foreground notification presentation
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let userInfo = notification.request.content.userInfo

        Logger.debug("🔔 AppDelegate: willPresent notification called")
        Logger.debug("🔔 AppDelegate: UserInfo: \(userInfo)")
        Logger.debug("🔔 AppDelegate: Notification content: \(notification.request.content)")

        completionHandler(Self.foregroundPresentationOptions(
            for: userInfo,
            identifier: notification.request.identifier,
            isRemote: notification.request.trigger is UNPushNotificationTrigger
        ))
    }

    /// A Paykit wake's generic alert isn't shown in the open app: its feed reads what arrived and shows that instead.
    static func foregroundPresentationOptions(
        for userInfo: [AnyHashable: Any],
        identifier: String? = nil,
        isRemote: Bool = false
    ) -> UNNotificationPresentationOptions {
        if PaykitWakePush.routeInApp(identifier: identifier, userInfo: userInfo, isRemote: isRemote) {
            return []
        }
        return [.banner, .badge, .sound]
    }

    /// Handle taps on notifications
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let request = response.notification.request

        if PaykitWakePush.routeInApp(
            identifier: request.identifier, userInfo: userInfo, isRemote: request.trigger is UNPushNotificationTrigger
        ) {
            // The app opened from the alert, so its feed reads what arrived.
        } else if userInfo["bitkit_action"] as? String == SparkExitManager.notificationAction {
            Task { @MainActor in SparkExitManager.shared.opensProgress = true }
        } else if userInfo["bitkit_action"] as? String == PaykitSubscriptionReminders.action {
            Task { @MainActor in PaykitSubscriptionReminders.Tap.shared.opensSubscriptions = true }
        } else {
            PushNotificationManager.shared.handleNotification(userInfo)
        }

        // TODO: if user tapped on an incoming tx we should open it on that tx view
        completionHandler()
    }
}

// MARK: - SwiftUI App

@main
struct BitkitApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate

    init() {
        UIWindow.appearance().overrideUserInterfaceStyle = .dark
        if Env.shouldResetTrezorEmulatorState {
            HwKnownDeviceStorage.removeAll()
            try? TrezorCredentialStorage.deleteAll()
        }
        _ = ToastWindowManager.shared
        ActivityService.swapHoldActivity = { PaykitSwapHold.live(paymentHash: $0.id)?.shown($0) }
        ActivityService.sentRequestNote = { PaykitSentRequest.note(forPaymentHash: $0, in: (try? PaykitSentRequestFile.live.load()) ?? []) }
        ActivityService.paidRequestNote = { PaykitMethodJournal(store: PaykitMethodJournalFile.live).note(forPaymentHash: $0) }
        ActivityService.sentRequestPayer = { PaykitSentRequest.payer(forPaymentHash: $0, in: (try? PaykitSentRequestFile.live.load()) ?? []) }
        ActivityService.sentRequestPayerForAddress = { PaykitSentRequest.payer(forAddress: $0, in: (try? PaykitSentRequestFile.live.load()) ?? []) }
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-contact-import-ui-test") {
                    ContactImportUITestFixture()
                } else if ProcessInfo.processInfo.arguments.contains("-allowances-ui-test") {
                    AllowancesUITestFixture()
                } else if ProcessInfo.processInfo.arguments.contains("-profile-recovery-ui-test") {
                    ProfileRecoveryUITestFixture()
                } else {
                    appContent
                }
            #else
                appContent
            #endif
        }
    }

    @ViewBuilder
    private var appContent: some View {
        if Env.isUnitTest, !Env.isTrezorEmulatorTesting {
            Text("Running tests...")
        } else {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}
