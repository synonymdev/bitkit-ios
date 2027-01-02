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
            DispatchQueue.main.async {
                PushNotificationManager.registerIfEnabled(authorized: settings.authorizationStatus == .authorized)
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

        completionHandler(Self.foregroundPresentationOptions(for: userInfo))
    }

    /// The app already opens a due subscription payment while in the foreground, so its notification stays silent.
    static func foregroundPresentationOptions(for userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        guard userInfo["bitkit_action"] as? String != PaykitSubscriptionReminders.action,
              userInfo[PaykitPushContext.requestKey] == nil else { return [] }
        if Env.paykitPushRelayOrigin != nil, PaykitPushWake.isRelayAlert(userInfo) {
            return []
        }
        if userInfo["bitkit_action"] as? String == PaykitPushContext.insufficientBalanceAction {
            return [.banner, .list, .badge, .sound]
        }
        return [.banner, .badge, .sound]
    }

    /// Handle taps on notifications
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Self.handleNotificationResponse(
            userInfo: response.notification.request.content.userInfo,
            actionIdentifier: response.actionIdentifier
        )

        // TODO: if user tapped on an incoming tx we should open it on that tx view
        completionHandler()
    }

    static func handleNotificationResponse(
        userInfo: [AnyHashable: Any],
        actionIdentifier: String,
        onUnhandled: ([AnyHashable: Any]) -> Void = { PushNotificationManager.shared.handleNotification($0) }
    ) {
        if userInfo["bitkit_action"] as? String == PaykitPushContext.insufficientBalanceAction {
            // Strictly informational notice: consume tap without logging payload or navigating to a payment prompt.
            return
        }

        if userInfo[PaykitPushContext.requestKey] != nil {
            if Env.paykitPushRelayOrigin != nil, actionIdentifier == UNNotificationDefaultActionIdentifier,
               let tap = PaykitPushTap(userInfo: userInfo)
            {
                Task { @MainActor in PaykitPushTap.Pending.shared.tap = tap }
            }
        } else if userInfo["bitkit_action"] as? String == SparkExitManager.notificationAction {
            Task { @MainActor in SparkExitManager.shared.opensProgress = true }
        } else if userInfo["bitkit_action"] as? String == PaykitSubscriptionReminders.action {
            let due = PaykitSubscriptionReminders.Reminder(userInfo: userInfo)
            Task { @MainActor in PaykitSubscriptionReminders.Tap.shared.due = due }
        } else {
            onUnhandled(userInfo)
        }
    }
}

// MARK: - SwiftUI App

@main
struct BitkitApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate

    init() {
        // Before Paykit or the node opens anything.
        OpenFileLimit.raise()
        UIWindow.appearance().overrideUserInterfaceStyle = .dark
        if Env.shouldResetTrezorEmulatorState {
            HwKnownDeviceStorage.removeAll()
            try? TrezorCredentialStorage.deleteAll()
        }
        _ = ToastWindowManager.shared
        ActivityService.swapHoldActivity = { PaykitSwapHold.live(paymentHash: $0.id)?.shown($0) }
        ActivityService.sentRequestNote = { PaykitSentRequest.note(forPaymentHash: $0, in: (try? PaykitSentRequestFile.live.load()) ?? []) }
        ActivityService.paidRequestNote = { PaykitMethodJournal.live.note(forPaymentHash: $0) }
        ActivityService.paymentsMadeAgain = {
            PaykitMethodJournal.live.paymentsMadeAgain().compactMapValues { attempt in
                attempt.nodeRecordMsBefore.map {
                    ActivityService.PaymentMadeAgain(
                        earlierRecordMs: $0, msats: attempt.msats, createdAtMs: attempt.createdAtMs,
                        contact: attempt.payee.flatMap { try? PaykitWalletContacts.publicKey($0) }
                    )
                }
            }
        }
        ActivityService.sentRequestPayer = { PaykitSentRequest.payer(forPaymentHash: $0, in: PaykitWalletRequests.shared.requestsWithPayers()) }
        ActivityService.sentRequestPayerForAddresses = {
            PaykitSentRequest.payer(forAddresses: $0, in: PaykitWalletRequests.shared.requestsWithPayers())
        }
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
