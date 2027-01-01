import SwiftUI

struct SwipeButton: View {
    let title: String
    let accentColor: Color
    /// Blocks interaction without presenting the post-swipe loading state.
    var isDisabled = false
    /// Blocks interaction and shows the knob spinner while an operation is running.
    var isLoading = false
    var isSubmitted = false
    var isComplete = false
    /// Optional binding for swipe progress (0...1), e.g. to drive animations in the parent.
    var swipeProgress: Binding<CGFloat>?
    /// Each change puts a submitted knob back at the start, for a swipe whose screen moved on without the swipe throwing.
    var resetCount = 0
    let onComplete: () async throws -> Void

    #if DEBUG
        /// Gets what a full swipe runs each time a button appears: a unit test cannot drag the knob.
        @MainActor static var onAppearForTests: ((@escaping () async throws -> Void) -> Void)?
    #endif

    @State private var offset: CGFloat = 0
    @State private var isSubmitting = false

    private var isBusy: Bool {
        isDisabled || isLoading || isSubmitted || isSubmitting || isComplete
    }

    private var showsSpinner: Bool {
        !isComplete && (isLoading || isSubmitted || isSubmitting)
    }

    private var contentOpacity: Double {
        isDisabled && !isLoading && !isSubmitted && !isSubmitting && !isComplete ? 0.5 : 1
    }

    private let buttonHeight: CGFloat = 76
    private let innerPadding: CGFloat = 16

    var body: some View {
        GeometryReader { geometry in
            let maxOffset = max(1, geometry.size.width - buttonHeight)
            let clampedOffset = isSubmitted || isComplete ? maxOffset : max(0, min(offset, maxOffset))
            let trailWidth = max(0, min(clampedOffset + (buttonHeight - innerPadding), geometry.size.width - innerPadding))
            let textProgress = clampedOffset / maxOffset
            let halfWidth = geometry.size.width / 2

            ZStack(alignment: .leading) {
                // Track
                RoundedRectangle(cornerRadius: buttonHeight / 2)
                    .fill(backgroundGradient)

                // Colored trail
                RoundedRectangle(cornerRadius: buttonHeight / 2)
                    .fill(accentColor.opacity(0.2))
                    .frame(width: trailWidth)
                    .frame(height: buttonHeight - innerPadding)
                    .padding(.horizontal, innerPadding / 2)
                    .mask {
                        RoundedRectangle(cornerRadius: buttonHeight / 2)
                            .frame(height: buttonHeight - innerPadding)
                            .padding(.horizontal, innerPadding / 2)
                    }
                    .opacity(contentOpacity)

                // Track text
                BodySSBText(title)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .opacity(Double(1.0 - textProgress) * contentOpacity)

                // Knob
                Circle()
                    .fill(accentColor)
                    .frame(width: buttonHeight - innerPadding, height: buttonHeight - innerPadding)
                    .overlay(
                        ZStack {
                            if showsSpinner {
                                ActivityIndicator(theme: .dark)
                            } else {
                                Image("arrow-right")
                                    .resizable()
                                    .frame(width: 24, height: 24)
                                    .foregroundColor(.gray7)
                                    .opacity(isComplete ? 0 : Double(1.0 - (clampedOffset / halfWidth)))

                                Image("check-mark")
                                    .resizable()
                                    .frame(width: 32, height: 32)
                                    .foregroundColor(.gray7)
                                    .opacity(isComplete ? 1 : Double(max(0, (clampedOffset - halfWidth) / halfWidth)))
                            }
                        }
                    )
                    .accessibilityIdentifier("GRAB")
                    .offset(x: clampedOffset)
                    .padding(.horizontal, innerPadding / 2)
                    .opacity(contentOpacity)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                guard !isBusy else { return }
                                withAnimation(.interactiveSpring()) {
                                    offset = value.translation.width
                                    swipeProgress?.wrappedValue = max(0, min(1, offset / maxOffset))
                                }
                            }
                            .onEnded { _ in
                                guard !isBusy else { return }
                                withAnimation(.spring()) {
                                    let threshold = geometry.size.width * 0.7
                                    if offset > threshold {
                                        Haptics.play(.medium)
                                        offset = geometry.size.width - buttonHeight
                                        swipeProgress?.wrappedValue = 1
                                        isSubmitting = true
                                        Task { @MainActor in
                                            do {
                                                try await onComplete()
                                            } catch {
                                                reset()
                                            }
                                        }
                                    } else {
                                        offset = 0
                                        swipeProgress?.wrappedValue = 0
                                    }
                                }
                            }
                    )
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: buttonHeight)
        .onChange(of: resetCount) {
            if isSubmitting {
                reset()
            }
        }
        #if DEBUG
        .onAppear { Self.onAppearForTests?(onComplete) }
        #endif
    }

    private func reset() {
        withAnimation(.spring(duration: 0.3)) {
            offset = 0
            swipeProgress?.wrappedValue = 0
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            isSubmitting = false
        }
    }

    private var backgroundGradient: LinearGradient {
        let colors: [Color] = [Color(hex: 0x2A2A2A), Color(hex: 0x1C1C1C)]
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }
}

#Preview {
    VStack(spacing: 20) {
        Spacer()

        SwipeButton(
            title: "Swipe To Pay",
            accentColor: .greenAccent
        ) {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            throw NSError(domain: "com.bitkit.test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Test error"])
        }

        SwipeButton(
            title: "Slide To Confirm",
            accentColor: .blueAccent
        ) {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            throw NSError(domain: "com.bitkit.test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Test error"])
        }

        SwipeButton(
            title: "Swipe To Transfer",
            accentColor: .purpleAccent
        ) {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            throw NSError(domain: "com.bitkit.test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Test error"])
        }

        Spacer()
    }
    .padding()
    .preferredColorScheme(.dark)
}
