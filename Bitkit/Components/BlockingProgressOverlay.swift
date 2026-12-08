import SwiftUI

/// Dims the screen under a spinner while an action that must not be interrupted, such as a delete, runs.
struct BlockingProgressOverlay: View {
    var body: some View {
        ZStack {
            Color.customBlack.opacity(0.72)
                .ignoresSafeArea()

            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                .scaleEffect(1.2)
        }
    }
}
