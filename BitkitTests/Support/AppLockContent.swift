import SwiftUI

@Observable
final class AppLock {
    var isLocked = false
}

/// Replaces its content while the lock is up and builds it anew afterwards, as the app does behind its PIN pad.
struct AppLockContent<Content: View>: View {
    let lock: AppLock
    @ViewBuilder let content: () -> Content

    var body: some View {
        if lock.isLocked {
            Color.black
        } else {
            content()
        }
    }
}
