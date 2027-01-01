import SwiftUI

/// Keeps the screen on while at least one view asks for it. Views that set `isIdleTimerDisabled` themselves would end
/// each other's request.
@MainActor
final class ScreenAwake {
    static let shared = ScreenAwake()

    private var holders: Set<UUID> = []
    private let apply: @MainActor (Bool) -> Void

    init(apply: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }) {
        self.apply = apply
    }

    func set(_ holder: UUID, _ keepsAwake: Bool) {
        if keepsAwake {
            holders.insert(holder)
        } else {
            holders.remove(holder)
        }
        apply(!holders.isEmpty)
    }
}

private struct KeepsScreenAwake: ViewModifier {
    let keepsAwake: Bool
    @State private var holder = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: keepsAwake, initial: true) { _, keepsAwake in ScreenAwake.shared.set(holder, keepsAwake) }
            .onAppear { ScreenAwake.shared.set(holder, keepsAwake) }
            .onDisappear { ScreenAwake.shared.set(holder, false) }
    }
}

extension View {
    /// Keeps the screen on while this view is shown and `keepsAwake` is true.
    func keepsScreenAwake(_ keepsAwake: Bool = true) -> some View {
        modifier(KeepsScreenAwake(keepsAwake: keepsAwake))
    }
}
