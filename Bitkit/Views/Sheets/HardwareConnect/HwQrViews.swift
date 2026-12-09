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
            let status: UrDecoderStatus
            do {
                status = try decoder.receive(frame: frame)
            } catch {
                // A frame of another code than the one being read starts that code afresh.
                decoder.reset()
                do {
                    status = try decoder.receive(frame: frame)
                } catch {
                    Logger.debug("Dropped a UR frame the decoder refused", context: "UrFrameScanner")
                    decoder.reset()
                    progress = 0
                    continue
                }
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

    var body: some View {
        ZStack {
            if let request = signer.request {
                let requestId = signer.requestId
                switch request {
                case let .signPsbt(frames):
                    HwQrSignContent(
                        frames: frames,
                        onSigned: { signer.complete($0, requestId: requestId) },
                        onCancel: { signer.cancel() }
                    )
                    .id(requestId)
                case let .verifyAddress(address):
                    HwQrAddressContent(address: address, onDone: { signer.complete(requestId: requestId) }, onCancel: { signer.cancel() })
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
                        if case let .cryptoPsbt(psbt) = payload {
                            onSigned(psbt)
                        } else {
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
