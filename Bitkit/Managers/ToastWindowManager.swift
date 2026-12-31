import Combine
import os
import SwiftUI
import UIKit

/// Motion for toast show/hide. Arrival is physical (a gentle spring settle); departure just
/// gets out of the way (a quick fade), mirroring Apple's system banner pattern.
enum ToastMotion {
    static let entrance: Animation = .snappy(duration: 0.4)
    static let exit: Animation = .easeOut(duration: exitDuration)
    /// Hit-test frame cleanup waits for the exit to finish, with a small buffer.
    static let exitSettleTime: Double = exitDuration + 0.1

    private static let exitDuration: Double = 0.2
}

@MainActor
class ToastWindowManager: ObservableObject {
    static let shared = ToastWindowManager()

    nonisolated static let disableAllToastsKey = "disableAllToasts"

    /// Dev-only switch: toasts are hidden only while dev mode and the toggle are both on.
    nonisolated static func areToastsDisabled(defaults: UserDefaults = .standard) -> Bool {
        let devMode = defaults.object(forKey: "showDevSettings") as? Bool ?? Env.isDebug
        return devMode && defaults.bool(forKey: disableAllToastsKey)
    }

    private var toastWindow: PassThroughWindow?
    private var toastHostingController: UIHostingController<ToastWindowView>?

    func updateToastFrame(globalFrame: CGRect) {
        guard let window = toastWindow else { return }
        // Convert from global (screen) coordinates to window coordinates
        let windowOrigin = window.convert(CGPoint.zero, to: nil)
        let convertedFrame = CGRect(
            origin: CGPoint(
                x: globalFrame.origin.x - windowOrigin.x,
                y: globalFrame.origin.y - windowOrigin.y
            ),
            size: globalFrame.size
        )
        window.toastFrame = convertedFrame
    }

    /// Sends when a toast is gone and no other follows.
    let becameFree = PassthroughSubject<Void, Never>()

    /// Whether a toast would be on screen at once. One that has to wait is lost when the app closes or a newer one comes.
    var canShowNow: Bool {
        ensureWindowExists()
        return toastWindow != nil && queuedToasts.isEmpty && currentToast?.interruptible != false
    }

    @Published var currentToast: Toast?
    /// Those that wait, in the order they came: each one that isn't interruptible, and at the end the latest of the others.
    private var queuedToasts: [Toast] = []
    /// What to do once the screen shows a toast; never done when the toast is dropped before.
    private var onShown: (id: UUID, action: @MainActor () -> Void)?
    private nonisolated static let removals = OSAllocatedUnfairLock(initialState: 0)
    /// How often `removePaymentToasts` ran, so that one still on its way then doesn't show after it.
    nonisolated static var paymentToastRemovals: Int {
        removals.withLock { $0 }
    }

    private var autoHideTask: Task<Void, Never>?
    private var autoHideStartTime: Date?
    private var autoHideDuration: Double = 0

    private init() {
        // Set up the window when the app starts
        DispatchQueue.main.async {
            self.setupToastWindow()
        }
    }

    func showToast(_ toast: Toast, onShown action: @escaping @MainActor () -> Void) {
        onShown = (toast.id, action)
        showToast(toast)
    }

    /// The screen shows `toast` now.
    func toastAppeared(_ toast: Toast) {
        guard let shown = onShown, shown.id == toast.id else { return }
        onShown = nil
        shown.action()
    }

    func showToast(_ toast: Toast) {
        // Ensure window is set up before showing toast
        ensureWindowExists()

        // If window still doesn't exist after trying to set it up, log and return
        guard toastWindow != nil else {
            Logger.error("ToastWindowManager: Cannot show toast - window not available")
            return
        }

        queuedToasts.removeAll(where: \.interruptible)
        queuedToasts.append(toast)
        if currentToast?.interruptible != false {
            showNextToast()
        }
    }

    private func showNextToast() {
        ensureWindowExists()
        guard let window = toastWindow else { return }
        let toast = queuedToasts.removeFirst()

        // Dismiss any existing toast first
        cancelAutoHide()
        window.hasToast = false
        window.toastFrame = .zero

        // Update window's toast state for hit testing
        window.hasToast = true

        // Show the toast with animation
        withAnimation(ToastMotion.entrance) {
            currentToast = toast
        }

        // Auto-hide if needed
        if toast.autoHide {
            scheduleAutoHide(after: toast.visibilityTime)
        }
    }

    func hideToast() {
        cancelAutoHide()
        toastWindow?.hasToast = false
        withAnimation(ToastMotion.exit) {
            currentToast = nil
        }
        // Clear frame after animation completes to avoid race conditions during animation
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ToastMotion.exitSettleTime * 1_000_000_000))
            // The frame is that of a toast shown meanwhile.
            guard let self, currentToast == nil else { return }
            toastWindow?.toastFrame = .zero
            showQueuedToast()
        }
    }

    /// Hides `toast`, but not another one that took its place meanwhile.
    func hideToast(_ toast: Toast) {
        guard currentToast?.id == toast.id else { return }
        hideToast()
    }

    /// Hides the toast with `accessibilityIdentifier`, so the next one that waits behind it shows.
    func removeToast(_ accessibilityIdentifier: String) {
        guard currentToast?.accessibilityIdentifier == accessibilityIdentifier else { return }
        hideToast()
    }

    /// Drops the messages about payment requests, payments to contacts and Allowances, on screen and waiting, as the identity they
    /// are for is gone, and the Allowances' notifications with them. The others stay, such as the one that says why it is.
    func removePaymentToasts() {
        Self.removals.withLock { $0 += 1 }
        PaykitAllowanceNotifier.removeAll()
        let isForPayment = { (toast: Toast) in
            ["PaymentRequest", "Allowance"].contains { toast.accessibilityIdentifier?.hasPrefix($0) == true }
        }
        queuedToasts.removeAll(where: isForPayment)
        if let currentToast, isForPayment(currentToast) {
            hideToast()
        }
    }

    func pauseAutoHide() {
        guard autoHideStartTime != nil else { return } // No active auto-hide to pause
        cancelAutoHide()

        // Calculate remaining time
        if let startTime = autoHideStartTime {
            let elapsed = Date().timeIntervalSince(startTime)
            let remaining = max(0, autoHideDuration - elapsed)
            autoHideDuration = remaining
            autoHideStartTime = nil
        }
    }

    func resumeAutoHide() {
        guard let toast = currentToast, toast.autoHide, autoHideStartTime == nil else { return }
        // Use remaining time if available, otherwise use full duration
        let delay = autoHideDuration > 0 ? autoHideDuration : toast.visibilityTime
        scheduleAutoHide(after: delay)
    }

    private func showQueuedToast() {
        guard currentToast == nil else { return }
        guard !queuedToasts.isEmpty else { return becameFree.send() }
        showNextToast()
    }

    private func scheduleAutoHide(after delay: Double) {
        cancelAutoHide()
        autoHideStartTime = Date()
        autoHideDuration = delay

        // Use Task instead of DispatchWorkItem for better SwiftUI integration
        autoHideTask = Task { @MainActor [weak self] in
            // Sleep for the delay duration
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))

            // Check if task was cancelled or toast no longer exists
            guard let self, !Task.isCancelled, currentToast != nil else { return }

            // Atomically update both hasToast and toastFrame
            toastWindow?.hasToast = false

            withAnimation(ToastMotion.exit) {
                self.currentToast = nil
            }

            // Clear frame after animation completes to avoid race conditions during animation
            try? await Task.sleep(nanoseconds: UInt64(ToastMotion.exitSettleTime * 1_000_000_000))
            guard !Task.isCancelled else { return }
            toastWindow?.toastFrame = .zero

            autoHideStartTime = nil
            autoHideDuration = 0
            showQueuedToast()
        }
    }

    private func cancelAutoHide() {
        autoHideTask?.cancel()
        autoHideTask = nil
        autoHideStartTime = nil
        autoHideDuration = 0
    }

    private func ensureWindowExists() {
        // Check if window already exists and is still valid
        if let existingWindow = toastWindow,
           existingWindow.windowScene != nil,
           !existingWindow.isHidden
        {
            return
        }

        // Window doesn't exist or is invalid, try to set it up
        setupToastWindow()
    }

    private func setupToastWindow() {
        // Try to find an active window scene
        guard let windowScene = findActiveWindowScene() else {
            Logger.warn("ToastWindowManager: No active window scene available")
            return
        }

        // Clean up old window if it exists
        if let oldWindow = toastWindow {
            oldWindow.isHidden = true
            oldWindow.rootViewController = nil
        }

        let window = PassThroughWindow(windowScene: windowScene)
        window.windowLevel = UIWindow.Level.alert + 1 // Above alerts and sheets
        window.backgroundColor = .clear
        window.isHidden = false

        let toastView = ToastWindowView(toastManager: self)
        let hostingController = UIHostingController(rootView: toastView)
        hostingController.view.backgroundColor = .clear

        window.rootViewController = hostingController

        toastWindow = window
        toastHostingController = hostingController
    }

    private func findActiveWindowScene() -> UIWindowScene? {
        // Try to find an active window scene from connected scenes
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene,
               windowScene.activationState == .foregroundActive || windowScene.activationState == .foregroundInactive
            {
                return windowScene
            }
        }

        // Fallback to any window scene if no active one found
        return UIApplication.shared.connectedScenes.first as? UIWindowScene
    }
}

/// Custom window that only intercepts touches on interactive elements
class PassThroughWindow: UIWindow {
    var hasToast: Bool = false
    var toastFrame: CGRect = .zero

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hitView = super.hitTest(point, with: event)

        // If the hit view is the root view controller's view (the background)
        if hitView == rootViewController?.view {
            // If a toast is showing, check if touch is within the toast's frame
            if hasToast && !toastFrame.isEmpty && toastFrame.contains(point) {
                return rootViewController?.view
            }

            return nil
        }

        return hitView
    }
}

struct ToastWindowView: View {
    @ObservedObject var toastManager: ToastWindowManager

    var body: some View {
        ZStack {
            // Transparent background that won't intercept touches
            Color.clear
                .allowsHitTesting(false)

            if let toast = toastManager.currentToast {
                VStack {
                    ToastView(
                        toast: toast,
                        onDismiss: { toastManager.hideToast(toast) },
                        onDragStart: toastManager.pauseAutoHide,
                        onDragEnd: toastManager.resumeAutoHide
                    )
                    .padding(.horizontal)
                    .allowsHitTesting(true) // Only the toast itself can be tapped
                    .overlay(
                        GeometryReader { toastGeometry in
                            Color.clear
                                .preference(
                                    key: ToastFramePreferenceKey.self,
                                    value: toastGeometry.frame(in: .global)
                                )
                        }
                    )

                    Spacer()
                        .allowsHitTesting(false) // Spacer doesn't intercept touches
                }
                .onAppear { toastManager.toastAppeared(toast) }
                .id(toast.id)
                // Materialize in place: the toast settles down from 12pt above its resting
                // position with a fade and a slight scale-up, reading as "arriving" without
                // sweeping the whole banner across the screen. Departure is a plain fade; the
                // toast has been read by then, so any exit motion is just noise.
                .transition(
                    .asymmetric(
                        insertion: .offset(y: -12).combined(with: .opacity).combined(with: .scale(scale: 0.98)),
                        removal: .opacity
                    )
                )
            }
        }
        .onPreferenceChange(ToastFramePreferenceKey.self) { frame in
            // Only update if frame is not empty (valid frame from GeometryReader)
            guard !frame.isEmpty else { return }
            toastManager.updateToastFrame(globalFrame: frame)
        }
        // No .animation(_:value:) here: it would override the withAnimation transactions in
        // ToastWindowManager and force both directions onto one curve. Show and hide set their
        // own (asymmetric) animations.
        .preferredColorScheme(.dark) // Force dark color scheme
    }
}

private struct ToastFramePreferenceKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}
