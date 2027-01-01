import SwiftUI

// MARK: - Quick Action Notification

/// Communication bridge between delegates and SwiftUI views
extension Notification.Name {
    static let quickActionSelected = Notification.Name("quickActionSelected")
    static let deepLinkReceived = Notification.Name("deepLinkReceived")
    static let paykitSubscriptionPaymentDue = Notification.Name("paykitSubscriptionPaymentDue")
}

struct PaykitSubscriptionNotificationTarget: Codable, Equatable {
    let payerIdentity: String
    let paymentRequestId: String
    let counterparty: String
    let billingPeriodStartsAt: String

    init?(userInfo: [AnyHashable: Any]) {
        guard let payerIdentity = userInfo["payer_identity"] as? String,
              let paymentRequestId = userInfo["payment_request_id"] as? String,
              let counterparty = userInfo["counterparty"] as? String,
              let billingPeriodStartsAt = userInfo["billing_period_starts_at"] as? String
        else { return nil }

        self.payerIdentity = payerIdentity
        self.paymentRequestId = paymentRequestId
        self.counterparty = counterparty
        self.billingPeriodStartsAt = billingPeriodStartsAt
    }

    func matches(_ request: PaykitPaymentRequest) -> Bool {
        paymentRequestId == request.paymentRequestId &&
            PubkyPublicKeyFormat.matches(counterparty, request.counterparty) &&
            request.billingPeriod.map {
                PaykitSubscriptionTimestamp.string(from: $0.startsAt) == billingPeriodStartsAt
            } == true
    }

    func matches(_ requestId: PaykitPaymentRequest.ID) -> Bool {
        paymentRequestId == requestId.paymentRequestId &&
            PubkyPublicKeyFormat.matches(counterparty, requestId.counterparty) &&
            requestId.billingPeriodStartsAt.map {
                PaykitSubscriptionTimestamp.string(from: $0) == billingPeriodStartsAt
            } == true
    }

    func matches(identity: String) -> Bool {
        PubkyPublicKeyFormat.matches(payerIdentity, identity)
    }
}

enum PaykitSubscriptionNotificationTargetStore {
    private static let key = "paykitSubscriptionNotificationTarget"

    static func save(_ target: PaykitSubscriptionNotificationTarget) {
        guard let data = try? JSONEncoder().encode(target) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func load() -> PaykitSubscriptionNotificationTarget? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(PaykitSubscriptionNotificationTarget.self, from: data)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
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
        let pushJson = WakePush.json(from: userInfo)
        Task { @MainActor in
            let result = await WakeManager.shared.handleBackgroundPush(pushJson: pushJson)
            completionHandler(result)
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

        completionHandler(Self.foregroundPresentationOptions(for: userInfo))
    }

    /// The app already shows a due subscription payment in-app while in the foreground, so its notification stays silent.
    static func foregroundPresentationOptions(for userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        guard userInfo["bitkit_action"] as? String != "paykit_subscription_due" else { return [] }
        return [.banner, .badge, .sound]
    }

    /// Handle taps on notifications
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo

        if userInfo["bitkit_action"] as? String == "paykit_subscription_due" {
            if let target = PaykitSubscriptionNotificationTarget(userInfo: userInfo) {
                PaykitSubscriptionNotificationTargetStore.save(target)
            }
            NotificationCenter.default.post(name: .paykitSubscriptionPaymentDue, object: nil, userInfo: userInfo)
        } else if userInfo["bitkit_action"] as? String == SparkExitManager.notificationAction {
            Task { @MainActor in SparkExitManager.shared.opensProgress = true }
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
        ActivityService.walletTransactionDetails = { await OnchainWallets.reading.transactionDetails(txid: $0, walletIndex: $1) }
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-contact-import-ui-test") {
                    ContactImportUITestFixture()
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
