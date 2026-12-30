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
    /// What the swipe approves, as shown. A swipe counts only if it is the same as the finger lifts as when it touched the knob.
    var confirms: AnyHashable?
    /// Runs as the finger lifts from a swipe that counts, before anything else can come ahead of `onComplete`.
    var onSwipe: () -> Void = {}
    let onComplete: () async throws -> Void

    @State private var offset: CGFloat = 0
    @State private var isSubmitting = false
    /// What the drag under way began on; nil while there is none.
    @State private var drag: Drag?
    /// Ends with the gesture, also where the system takes the touch over and `onEnded` doesn't come.
    @GestureState private var isTouching = false

    private struct Drag {
        let wasBusy: Bool
        let confirms: AnyHashable?
    }

    /// Whether a finger on the knob can still complete a swipe: its button was on as it came down, and what it came down on
    /// is still what is shown.
    static func counts(wasBusy: Bool, began: AnyHashable?, now: AnyHashable?) -> Bool {
        !wasBusy && began == now
    }

    /// Whether a lifted finger completes the swipe: one that still counts, far enough on a button that is still on.
    static func completes(way: CGFloat, width: CGFloat, wasBusy: Bool, isBusy: Bool, began: AnyHashable?, now: AnyHashable?) -> Bool {
        counts(wasBusy: wasBusy, began: began, now: now) && !isBusy && way > width * 0.7
    }

    /// The finger on the knob can't complete, so the button must not look ready until it lifts.
    private var isTouchSpent: Bool {
        drag.map { !Self.counts(wasBusy: $0.wasBusy, began: $0.confirms, now: confirms) } ?? false
    }

    private var isBusy: Bool {
        isDisabled || isLoading || isSubmitted || isSubmitting || isComplete
    }

    private var showsSpinner: Bool {
        !isComplete && (isLoading || isSubmitted || isSubmitting)
    }

    private var contentOpacity: Double {
        (isDisabled || isTouchSpent) && !isLoading && !isSubmitted && !isSubmitting && !isComplete ? 0.5 : 1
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
                        // From the touch on, so the button's state and `confirms` are taken as the finger comes down.
                        DragGesture(minimumDistance: 0)
                            .updating($isTouching) { _, isTouching, _ in
                                isTouching = true
                            }
                            .onChanged { value in
                                let began = drag ?? Drag(wasBusy: isBusy, confirms: confirms)
                                drag = began
                                guard !began.wasBusy, !isBusy else { return }
                                withAnimation(.interactiveSpring()) {
                                    offset = value.translation.width
                                    swipeProgress?.wrappedValue = max(0, min(1, offset / maxOffset))
                                }
                            }
                            .onEnded { value in
                                let began = drag
                                drag = nil
                                // The way of this drag alone, whatever the knob still had of an earlier one.
                                guard let began, Self.completes(
                                    way: value.translation.width, width: geometry.size.width, wasBusy: began.wasBusy,
                                    isBusy: isBusy, began: began.confirms, now: confirms
                                ) else {
                                    goBack()
                                    return
                                }
                                onSwipe()
                                withAnimation(.spring()) {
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
                                }
                            }
                    )
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: buttonHeight)
        .onChange(of: isTouching) { _, isTouching in
            if !isTouching, drag != nil {
                drag = nil
                goBack()
            }
        }
        .onChange(of: resetCount) {
            if isSubmitting {
                reset()
            }
        }
    }

    /// Puts the knob of a swipe that didn't complete back, but never one that was submitted.
    private func goBack() {
        guard !isSubmitting else { return }
        withAnimation(.spring()) {
            offset = 0
            swipeProgress?.wrappedValue = 0
        }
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
