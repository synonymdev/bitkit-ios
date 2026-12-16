import BitkitCore
import CoreImage.CIFilterBuiltins
import PhotosUI
import SwiftUI
import UIKit

/// Shows `frames` one after another in a loop, the animated QR code the Jade scans for a message too
/// large for one code. A single frame shows still. Each frame is drawn once and reused.
struct AnimatedQR: View {
    let frames: [String]

    /// How long each frame shows; the Jade's camera reads one in well under that.
    private static let frameInterval: Duration = .milliseconds(300)

    @State private var images: [UIImage] = []
    @State private var index = 0

    var body: some View {
        ZStack {
            Color.white
            if !images.isEmpty {
                Image(uiImage: images[index % images.count])
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(8)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .cornerRadius(8)
        .frame(maxWidth: 400)
        .task(id: frames) {
            index = 0
            images = Self.render(frames)
            guard images.count > 1 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.frameInterval)
                index = (index + 1) % images.count
            }
        }
        .accessibilityIdentifier("HwQrCode")
    }

    /// One pixel per module. Uppercase fits the alphanumeric QR mode, so each frame needs fewer modules.
    private static func render(_ frames: [String]) -> [UIImage] {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        return frames.compactMap { frame in
            filter.message = Data(frame.uppercased().utf8)
            guard let output = filter.outputImage, let cgImage = context.createCGImage(output, from: output.extent) else {
                return nil
            }
            return UIImage(cgImage: cgImage)
        }
    }
}

/// Camera that reads an animated UR QR code frame by frame and returns the whole message once. Several
/// frames in one code, separated by whitespace, are read in turn.
struct UrFrameScanner: View {
    let onPayload: (UrPayload) -> Void

    @State private var decoder = UrDecoder()
    @State private var progress = 0.0
    @State private var isManualEntryPresented = false
    @State private var manualEntry = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Scanner(
                onScan: { payload in
                    await MainActor.run { receive(payload.string) }
                },
                onImageSelection: { item in
                    guard let item, let payload = try? await QRCodeImageDecoder.decode(item) else { return }
                    await MainActor.run { receive(payload.string) }
                }
            )

            if progress > 0 {
                BodyMText(t("hardware__qr_progress", variables: ["percent": "\(min(99, max(0, Int(progress * 100))))"]))
                    .accessibilityIdentifier("HwQrProgress")
            }

            if Env.isE2E {
                CustomButton(title: "Enter QRCode String", variant: .secondary, shouldExpand: true) {
                    manualEntry = ""
                    isManualEntryPresented = true
                }
                .accessibilityIdentifier("ScanPrompt")
            }
        }
        .sheet(isPresented: $isManualEntryPresented) {
            ScannerManualEntryPrompt(
                text: $manualEntry,
                onSubmit: {
                    isManualEntryPresented = false
                    receive(manualEntry)
                },
                onCancel: { isManualEntryPresented = false }
            )
            .presentationDetents([.fraction(0.35)])
            .presentationDragIndicator(.visible)
        }
    }

    private func receive(_ scanned: String?) {
        // A stray code that is no UR frame leaves the progress of the one being read.
        let frames = (scanned ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
            .filter { $0.lowercased().hasPrefix("ur:") }
        for frame in frames {
            // The decoder starts another code's frames afresh itself, and keeps its progress past a frame it refuses. It
            // refuses a new code's frames as too large while it still holds many frames of a longer one: that code
            // starts afresh here instead.
            let status: UrDecoderStatus
            do {
                status = try decoder.receive(frame: frame)
            } catch UrError.TooLarge {
                // Tried on a fresh decoder first: a stray frame leaves the scan in progress.
                let fresh = UrDecoder()
                guard let restarted = try? fresh.receive(frame: frame) else { continue }
                decoder = fresh
                status = restarted
            } catch {
                Logger.debug("Dropped a UR frame the decoder refused", context: "UrFrameScanner")
                continue
            }
            progress = status.progress
            if let payload = status.payload {
                decoder.reset()
                progress = 0
                onPayload(payload)
                return
            }
        }
    }
}

/// Adds a Jade in QR mode: scan its xpub QR code, answering its unlock QR code first when it asks.
struct HwQrScanView: View {
    let pinReply: [String]?
    let isWorking: Bool
    let errorMessage: String?
    let onScanned: (UrPayload) -> Void
    let onPinReplyDone: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("hardware__connect_title"))
                .padding(.horizontal, 16)

            VStack(alignment: .leading, spacing: 16) {
                BodyMText(t(pinReply != nil ? "hardware__qr_unlock_text" : "hardware__qr_pair_text"))

                if let pinReply {
                    AnimatedQR(frames: pinReply)
                        .frame(maxWidth: .infinity)
                } else {
                    UrFrameScanner(onPayload: onScanned)
                        .disabled(isWorking)
                }

                if let errorMessage {
                    BodyMText(errorMessage, textColor: .redAccent)
                        .accessibilityIdentifier("HardwareWalletQrError")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 16)
            .padding(.bottom, 16)

            VStack(spacing: 16) {
                if pinReply != nil {
                    CustomButton(title: t("common__continue"), shouldExpand: true) {
                        onPinReplyDone()
                    }
                    .accessibilityIdentifier("HardwareWalletQrUnlockDone")
                }

                CustomButton(title: t("common__cancel"), variant: .secondary, shouldExpand: true) {
                    onCancel()
                }
                .accessibilityIdentifier("HardwareWalletQrCancel")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HardwareWalletQrScreen")
    }
}

// MARK: - Overlay

/// Full-screen device step for a wallet added by QR code, shown whenever `HwQrSigner` has a request: an
/// address for the Jade to check, or a PSBT for it to sign and show back. It sits in its own window above
/// every sheet, so the send, transfer and receive flows need no QR screens of their own.
struct HwQrOverlay: View {
    let signer: HwQrSigner

    @State private var unlock: HwQrUnlockViewModel

    init(signer: HwQrSigner) {
        self.signer = signer
        _unlock = State(initialValue: HwQrUnlockViewModel(signer: signer))
    }

    var body: some View {
        ZStack {
            if let request = signer.request {
                let requestId = signer.requestId
                if let state = unlock.state, state.requestId == requestId {
                    HwQrUnlockContent(
                        state: state,
                        onPinRequest: { unlock.onPinRequestScanned($0, requestId: requestId, fromUnlockStep: true) },
                        onDone: { unlock.onUnlockDone() }
                    )
                } else {
                    switch request {
                    case let .signPsbt(frames):
                        HwQrSignContent(
                            frames: frames,
                            onSigned: { signer.complete($0, requestId: requestId) },
                            onPinRequest: { unlock.onPinRequestScanned($0, requestId: requestId) },
                            onUnlock: { unlock.onUnlockTapped(requestId: requestId) },
                            onCancel: { signer.cancel() }
                        )
                        .id(requestId)
                    case let .verifyAddress(address):
                        HwQrAddressContent(
                            address: address,
                            onDone: { signer.complete(requestId: requestId) },
                            onUnlock: { unlock.onUnlockTapped(requestId: requestId) },
                            onCancel: { signer.cancel() }
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(SheetBackgroundModifier(base: .black, applyGradient: true))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HwQrOverlay")
    }
}

private struct HwQrSignContent: View {
    let frames: [String]
    let onSigned: (String) -> Void
    let onPinRequest: (Data) -> Void
    let onUnlock: () -> Void
    let onCancel: () -> Void

    @State private var isScanning = false
    @State private var showsError = false

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("hardware__send_sign_title"))
                .padding(.horizontal, 16)

            VStack(alignment: .leading, spacing: 16) {
                BodyMText(t(isScanning ? "hardware__qr_sign_scan_text" : "hardware__qr_sign_show_text"))

                if isScanning {
                    UrFrameScanner { payload in
                        // A photo decoded after Back answers a step that no longer shows.
                        guard isScanning else { return }
                        switch payload {
                        case let .cryptoPsbt(psbt):
                            onSigned(psbt)
                        // A Jade that powered off since asks to unlock before it signs.
                        case let .cbor(urType, cbor) where urType == HwQrSigner.urTypeJadePin:
                            onPinRequest(cbor)
                        default:
                            showsError = true
                        }
                    }

                    if showsError {
                        BodyMText(t("hardware__qr_sign_error"), textColor: .redAccent)
                    }
                } else {
                    AnimatedQR(frames: frames)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 16)
            .padding(.bottom, 16)

            VStack(spacing: 16) {
                if !isScanning {
                    CustomButton(title: t("hardware__qr_sign_scan_button"), shouldExpand: true) {
                        isScanning = true
                    }
                    .accessibilityIdentifier("HwQrScanSigned")

                    HwQrUnlockButton(action: onUnlock)
                } else {
                    // Back to the PSBT QR code, for a Jade that has not read every frame yet; Cancel declines the send.
                    CustomButton(title: t("common__back"), variant: .secondary, shouldExpand: true) {
                        isScanning = false
                        showsError = false
                    }
                    .accessibilityIdentifier("HwQrSignBack")
                }

                CustomButton(title: t("common__cancel"), variant: .secondary, shouldExpand: true) {
                    onCancel()
                }
                .accessibilityIdentifier("HwQrCancel")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }
}

private struct HwQrAddressContent: View {
    let address: String
    let onDone: () -> Void
    let onUnlock: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("hardware__verify_address"))
                .padding(.horizontal, 16)

            VStack(alignment: .leading, spacing: 16) {
                BodyMText(t("hardware__qr_address_text"))

                QR(content: address)
                    .frame(maxWidth: 400)
                    .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 16)

            VStack(spacing: 16) {
                CustomButton(title: t("common__continue"), shouldExpand: true) {
                    onDone()
                }
                .accessibilityIdentifier("HwQrAddressDone")

                HwQrUnlockButton(action: onUnlock)

                CustomButton(title: t("common__cancel"), variant: .secondary, shouldExpand: true) {
                    onCancel()
                }
                .accessibilityIdentifier("HwQrCancel")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }
}

private struct HwQrUnlockButton: View {
    let action: () -> Void

    var body: some View {
        CustomButton(title: t("hardware__qr_unlock_button"), variant: .tertiary, shouldExpand: true) {
            action()
        }
        .accessibilityIdentifier("HwQrUnlock")
    }
}

/// Unlocks a Jade that powered off: scan its unlock QR code, show the PIN server's reply, then go back.
private struct HwQrUnlockContent: View {
    let state: HwQrUnlockViewModel.State
    let onPinRequest: (Data) -> Void
    let onDone: () -> Void

    @State private var showsWrongCode = false

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("hardware__qr_unlock_button"))
                .padding(.horizontal, 16)

            VStack(alignment: .leading, spacing: 16) {
                BodyMText(t(state.reply != nil ? "hardware__qr_unlock_reply_text" : "hardware__qr_unlock_scan_text"))

                if let reply = state.reply {
                    AnimatedQR(frames: reply)
                        .frame(maxWidth: .infinity)
                } else {
                    UrFrameScanner { payload in
                        if case let .cbor(urType, cbor) = payload, urType == HwQrSigner.urTypeJadePin {
                            showsWrongCode = false
                            onPinRequest(cbor)
                        } else {
                            showsWrongCode = true
                        }
                    }
                    .disabled(state.isFetching)

                    if showsWrongCode {
                        BodyMText(t("hardware__qr_unlock_wrong_code"), textColor: .redAccent)
                    }
                }

                if state.showsError {
                    BodyMText(t("hardware__qr_unlock_error"), textColor: .redAccent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 16)
            .padding(.bottom, 16)

            VStack(spacing: 16) {
                if state.reply != nil {
                    CustomButton(title: t("common__continue"), shouldExpand: true) {
                        onDone()
                    }
                    .accessibilityIdentifier("HwQrUnlockDone")
                } else {
                    CustomButton(title: t("common__back"), variant: .secondary, shouldExpand: true) {
                        onDone()
                    }
                    .accessibilityIdentifier("HwQrUnlockBack")
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }
}

/// Hosts `HwQrOverlay` in a window of its own: send, transfer and receive run in sheets, which a view in
/// the app's root would sit under. Toasts stay above it.
@MainActor
final class HwQrOverlayWindow {
    static let shared = HwQrOverlayWindow()

    private var window: UIWindow?

    func setPresented(_ isPresented: Bool) {
        if isPresented {
            show()
        } else {
            window?.isHidden = true
            window?.rootViewController = nil
            window = nil
        }
    }

    private func show() {
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            Logger.warn("No window scene to show the QR overlay in", context: "HwQrOverlayWindow")
            return
        }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        let host = UIHostingController(
            rootView: AnyView(
                HwQrOverlay(signer: .shared)
                    .environment(CameraManager.shared)
                    .preferredColorScheme(.dark)
            )
        )
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        self.window = window
    }
}
