@testable import Bitkit
import BitkitCore
import struct Paykit.OneTimeRequest
import struct Paykit.RequestId
import SwiftUI
import XCTest

@MainActor
final class ComponentSizingTests: XCTestCase {
    func testButtonsPreserveDefaultHeightsAndGrowForLargeText() {
        for variant in [CustomButton.Variant.primary, .secondary, .tertiary] {
            for isLoading in [false, true] {
                let button = CustomButton(title: "Continue", variant: variant, isLoading: isLoading)
                XCTAssertEqual(height(of: button, width: 343, size: .large), 56, accuracy: 1)
            }
            let title = "Cross-Network Deposits"
            let button = CustomButton(title: title, variant: variant)
            let textHeight = height(of: BodySSBText(title).fixedSize(horizontal: false, vertical: true), width: 311, size: .accessibility5)
            XCTAssertGreaterThanOrEqual(height(of: button, width: 343, size: .accessibility5), textHeight + 24)
        }
        let manualEntry = RectangleButton(icon: "pencil", title: "Enter Manually", testID: "ManualEntry", action: {})
        XCTAssertEqual(height(of: manualEntry, width: 343, size: .large), 72, accuracy: 1)
        XCTAssertGreaterThan(height(of: manualEntry, width: 343, size: .accessibility5), 72)
        for variant in [CustomButton.Variant.primary, .secondary] {
            XCTAssertEqual(height(of: CustomButton(title: "Details", variant: variant, size: .small), width: 160, size: .large), 40, accuracy: 1)
        }
    }

    func testRequestButtonsStackOnlyWhenALabelDoesNotFitOnOneLine() {
        for size in [CustomButton.Size.small, .large] {
            let dismiss = CustomButton(
                title: "Dismiss", variant: .secondary, size: size, icon: Color.clear.frame(width: 16, height: 16), shouldExpand: true
            )
            let pay = CustomButton(title: "Pay", size: size, icon: Color.clear.frame(width: 16, height: 16), shouldExpand: true)
            let both = PaymentRequestActions {
                dismiss
                pay
            }
            XCTAssertEqual(height(of: both, width: 288, size: .large), size.height, accuracy: 1)

            // On a line of its own, a label is as high as with all the room it wants.
            let oneLine = height(of: dismiss, width: 1000, size: .accessibility5) + height(of: pay, width: 1000, size: .accessibility5)
            XCTAssertEqual(height(of: both, width: 288, size: .accessibility5), oneLine + 16, accuracy: 1)
            XCTAssertEqual(height(of: PaymentRequestActions { pay }, width: 288, size: .large), size.height, accuracy: 1)
        }
    }

    func testACardShowsTheWholeWarningThatItsRequestMayBePaid() {
        let entry = PaymentRequestEntry.incoming(PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data([7]), requestHash: Data([1])), record: Data([1]), amount: PaykitBitcoin.amount(sats: 1500),
                paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .open, held: nil, manualOnly: true, divergent: false,
                receipt: nil
            ),
            payee: "pubkypayee"
        ), needsCheck: true)
        func card(_ status: String) -> some View {
            PaymentRequestCard(request: entry, status: status)
                .environmentObject(ContactsManager())
                .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
                .environmentObject(SettingsViewModel.shared)
        }
        func text(_ status: String) -> some View {
            CaptionMText(status).fixedSize(horizontal: false, vertical: true)
        }

        XCTAssertEqual(entry.statusText, t("wallet__payment_request_needs_check"))
        for size in [DynamicTypeSize.large, .accessibility5] {
            let grown = height(of: card(entry.statusText), width: 280, size: size) - height(of: card("Paid"), width: 280, size: size)
            let needed = height(of: text(entry.statusText), width: 248, size: size) - height(of: text("Paid"), width: 248, size: size)
            XCTAssertGreaterThanOrEqual(grown, needed - 1, "\(size)")
        }
    }

    func testTitlesAndCameraPermissionGrowForLargeText() {
        let header = NavigationBar(title: "Cross-Network Deposits")
            .environmentObject(AppViewModel()).environmentObject(NavigationViewModel())
        XCTAssertEqual(height(of: header, width: 343, size: .large), 48, accuracy: 1)
        XCTAssertGreaterThan(height(of: header, width: 343, size: .accessibility5), 100)
        let sheet = SheetHeader(title: "Select Network", showBackButton: true)
        XCTAssertGreaterThan(height(of: sheet, width: 280, size: .accessibility5), height(of: sheet, width: 280, size: .large))
        let permission = ScannerPermissionRequest(onRequestPermission: {}).fixedSize(horizontal: false, vertical: true)
        XCTAssertGreaterThan(height(of: permission, width: 280, size: .accessibility5), height(of: permission, width: 280, size: .large))
    }

    func testDepositRowsGrowToShowNetworkStatusAndAmountAtAccessibilitySizes() {
        let deposit = UsdtDeposit(id: "deposit", network: "bsc", asset: "USDT", amount: 50_000_001,
                                  sourceTx: "0x" + String(repeating: "ab", count: 32), status: "held",
                                  code: "standing_route_unavailable", refundTx: nil)
        let row = UsdtDepositRow(deposit: deposit, hideBalance: false)
        let amount = usdtOverviewAmount(50_000_001)
        for width: CGFloat in [280, 320] {
            let textWidth = width - 32
            let networkHeight = height(of: BodyMSBText(deposit.networkLabel, kerning: 0, lineHeight: 22)
                .fixedSize(horizontal: false, vertical: true), width: textWidth, size: .accessibility5)
            let statusHeight = height(of: CaptionBText(deposit.statusText, kerning: 0, lineHeight: 18)
                .fixedSize(horizontal: false, vertical: true), width: textWidth, size: .accessibility5)
            let amountHeight = height(of: BodyMSBText(amount + " USDT", kerning: 0, lineHeight: 22)
                .fixedSize(horizontal: false, vertical: true), width: textWidth, size: .accessibility5)
            let fiatHeight = height(of: CaptionBText("$" + amount, textColor: .textSecondary, kerning: 0, lineHeight: 18)
                .fixedSize(horizontal: false, vertical: true), width: textWidth, size: .accessibility5)
            let contentHeight = 40 + networkHeight + statusHeight + amountHeight + fiatHeight
            XCTAssertEqual(height(of: row, width: width, size: .accessibility5), contentHeight + 64, accuracy: 1)
        }
    }

    func testDepositRowsUseTheFullAvailableWidthWithLargeText() {
        for network in ["polygon", "tron"] {
            let deposit = UsdtDeposit(id: "deposit", network: network, asset: "USDT", amount: 1_000_000,
                                      sourceTx: "0x" + String(repeating: "ab", count: 32), status: "pending", code: nil, refundTx: nil)
            let row = UsdtDepositRow(deposit: deposit, hideBalance: false)
            for width: CGFloat in [280, 320] {
                let controller = UIHostingController(rootView: row.environment(\.dynamicTypeSize, .accessibility1))
                XCTAssertEqual(controller.sizeThatFits(in: CGSize(width: width, height: 10000)).width, width, accuracy: 1)
            }
        }
    }

    func testNumberPadKeysShowTheirWholeTextOnASmallScreenWithLargeText() throws {
        for size in [DynamicTypeSize.large, .accessibility5] {
            let pad = try whitePixels(of: NumberPad(type: .integer) { _ in }.frame(width: 343), size: size)
            let keyHeight = pad.height / 4
            let key = pad.points.filter { $0.x < pad.width / 3 && $0.y >= pad.height - keyHeight }
            let digits = runs(of: key.map(\.x))

            XCTAssertEqual(digits.count, 3, "The key reads 000 at \(size)")
            let widths = digits.map(\.count)
            XCTAssertLessThanOrEqual((widths.max() ?? 0) - (widths.min() ?? 0), 2, "All three are zeros at \(size)")
        }
    }

    func testAnAmountShowsAllItsDigitsWithLargeText() throws {
        for value in ["1 234 567", "12 345 678"] {
            let glyphs = try [DynamicTypeSize.large, .accessibility5].map { size in
                let amount = NumberPadAmountText(value: value, symbol: "").frame(width: 343, alignment: .leading)
                    .environment(\.colorScheme, .dark)
                return try runs(of: whitePixels(of: amount, size: size).points.map(\.x)).count
            }

            XCTAssertEqual(glyphs.last, glyphs.first, value)
            XCTAssertEqual(glyphs.first, value.filter(\.isNumber).count, value)
        }
    }

    func testNumberPadActionButtonsShowTheirWholeTextWithLargeText() throws {
        for lineHeight in [nil, CGFloat(18)] {
            for size in [DynamicTypeSize.large, .accessibility5] {
                let button = NumberPadActionButton(text: "Bitcoin", titleLineHeight: lineHeight, color: .white) {}
                let pixels = try whitePixels(of: button, size: size)
                let rows = pixels.points.map(\.y)

                XCTAssertEqual(pixels.height, 28)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(rows.min()), 3, "The text is cut off at the top at \(size)")
                XCTAssertLessThanOrEqual(try XCTUnwrap(rows.max()), 24, "The text is cut off at the bottom at \(size)")
            }
        }
    }

    /// The stretches of neighboring `positions`.
    private func runs(of positions: [Int]) -> [ClosedRange<Int>] {
        Set(positions).sorted().reduce(into: []) { runs, x in
            if let last = runs.last, last.upperBound == x - 1 {
                runs[runs.count - 1] = last.lowerBound ... x
            } else {
                runs.append(x ... x)
            }
        }
    }

    /// Where `view` draws in white, at one pixel a point.
    private func whitePixels(of view: some View, size: DynamicTypeSize) throws -> (width: Int, height: Int, points: [(x: Int, y: Int)]) {
        let image = try XCTUnwrap(ImageRenderer(content: view.environment(\.dynamicTypeSize, size)).cgImage)
        let (width, height) = (image.width, image.height)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: width * height)
        let points = (0 ..< width * height).filter { pixels[$0] > 200 }.map { (x: $0 % width, y: $0 / width) }
        return (width, height, points)
    }

    private func height(of view: some View, width: CGFloat, size: DynamicTypeSize) -> CGFloat {
        let controller = UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
        return controller.sizeThatFits(in: CGSize(width: width, height: 10000)).height
    }
}
