import Foundation
import os
import SwiftUI

@MainActor
final class SessionManager: ObservableObject {
    @Published private(set) var id = UUID()
    private(set) var receiveSessionIsCurrent = OSAllocatedUnfairLock(initialState: true)
    /// When true, the next AppScene instance should skip showing the splash
    @Published var skipSplashOnce = false

    func bump() {
        receiveSessionIsCurrent.withLock { $0 = false }
        receiveSessionIsCurrent = OSAllocatedUnfairLock(initialState: true)
        id = UUID()
    }
}
