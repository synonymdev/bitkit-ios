import SwiftUI

struct InitializingWalletView: View {
    @State private var rocketOffset: CGSize = .zero
    @State private var rotation: Double = 0
    @State private var percentage: Double = 0
    @State private var timer: Timer?
    @State private var shouldStopAnimation = false
    /// `isStarted` for the timer, whose closure keeps the view it was made with.
    @State private var hasStarted: Bool

    let isStarted: Bool
    let onComplete: () -> Void

    init(
        isStarted: Bool,
        initialPercentage: Double = 0,
        onComplete: @escaping () -> Void
    ) {
        self.isStarted = isStarted
        _hasStarted = State(initialValue: isStarted)
        _percentage = State(initialValue: initialPercentage)
        self.onComplete = onComplete
    }

    private func handleCompletion() {
        guard isStarted, !shouldStopAnimation else { return }
        timer?.invalidate()
        shouldStopAnimation = true
        Haptics.stopHaptics()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            Haptics.notify(.success)
            onComplete()
        }
    }

    private func animateSpinnerSequence() {
        // First animation: rotate to -180 degrees over 2.0 seconds
        withAnimation(.easeInOut(duration: 2.0)) {
            rotation = -180
        }

        // After 2.0 seconds, pause for 100ms, then continue to -360 degrees
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                withAnimation(.easeInOut(duration: 2.0)) {
                    rotation = -360
                }

                // After the full rotation, reset and repeat
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    rotation = 0
                    animateSpinnerSequence()
                }
            }
        }
    }

    private func animateRocketSequence(geometry: GeometryProxy) {
        // Stop if animation should be stopped
        guard !shouldStopAnimation else { return }

        // Play haptic synced with animation
        Haptics.rocket(duration: 2.5)

        // Single continuous animation with custom timing
        let totalDuration = 2.5
        let finalX = geometry.size.width / 2 + 128
        let finalY = -(geometry.size.height * 0.3)

        withAnimation(.easeInOut(duration: totalDuration)) {
            rocketOffset = CGSize(width: finalX, height: finalY)
        }

        // After rocket is off screen, pause then reset and repeat
        DispatchQueue.main.asyncAfter(deadline: .now() + totalDuration) {
            // Pause off screen for 1 second
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                // Reset to starting position (instant, no animation)
                rocketOffset = CGSize(
                    width: -(geometry.size.width / 2) - 128,
                    height: geometry.size.height * 0.5
                )

                // Start next loop
                animateRocketSequence(geometry: geometry)
            }
        }
    }

    private var spinner: some View {
        ZStack {
            Image("loading-circle")
                .resizable()
                .scaledToFit()
                .frame(width: 192, height: 192)
                .rotationEffect(.degrees(rotation))
                .onAppear {
                    animateSpinnerSequence()
                }

            Text("\(Int(percentage))%")
                .font(.custom(Fonts.bold, size: 48))
                .foregroundColor(.brandAccent)
                .kerning(-1)
                .onAppear {
                    timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                        if percentage < 100 {
                            // Base increment speed
                            let baseIncrement: Double = hasStarted ? 1.2 : 0.5

                            // Progressive slowdown until the wallet has started
                            let increment: Double = if !hasStarted {
                                if percentage >= 80 {
                                    baseIncrement * 0.125 // Halved three times (0.5 * 0.5 * 0.5)
                                } else if percentage >= 70 {
                                    baseIncrement * 0.25 // Halved twice (0.5 * 0.5)
                                } else if percentage >= 60 {
                                    baseIncrement * 0.5 // Halved once
                                } else {
                                    baseIncrement
                                }
                            } else {
                                baseIncrement
                            }

                            percentage = min(percentage + increment, 100)
                        }
                    }
                }
                .onChange(of: isStarted) { _, finish in
                    hasStarted = finish
                    if finish && percentage >= 99.9 {
                        percentage = 100
                        handleCompletion()
                    }
                }
                .onChange(of: percentage) { _, newPercentage in
                    if newPercentage >= 99.9 && isStarted {
                        percentage = 100
                        handleCompletion()
                    }
                }
                .onDisappear {
                    timer?.invalidate()
                }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // Rocket first (back)
                Image("rocket2")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 256, height: 256)
                    .offset(rocketOffset)
                    .onAppear {
                        // Initial position setup
                        rocketOffset = CGSize(
                            width: -(geometry.size.width / 2) - 70,
                            height: geometry.size.height * 0.4
                        )

                        // Small delay before starting animation
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            // Start the rocket animation sequence
                            animateRocketSequence(geometry: geometry)
                        }
                    }

                // Content second (front)
                VStack(spacing: 32) {
                    spinner

                    DisplayText(t("onboarding__loading_header"))
                }
                .padding(.horizontal, 32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .keepsScreenAwake()
        .onDisappear {
            timer?.invalidate()
            if !shouldStopAnimation {
                shouldStopAnimation = true
                Haptics.stopHaptics()
            }
        }
    }
}

#Preview("Dark") {
    InitializingWalletView(isStarted: false) {}
        .preferredColorScheme(.dark)
}

#Preview("Light") {
    InitializingWalletView(isStarted: false) {}
        .preferredColorScheme(.light)
}
