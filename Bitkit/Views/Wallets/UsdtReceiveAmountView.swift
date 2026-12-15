import BitkitCore
import SwiftUI

struct UsdtReceiveAmountView: View {
    @Binding var amount: String
    let busy: Bool
    let error: String?
    let allowEmpty: Bool
    let onContinue: () async -> Void

    private var canContinue: Bool {
        !busy && (amount.isEmpty ? allowEmpty : Self.atomicAmount(amount) != nil)
    }

    /// The typed amount in atomic USDT units, or nil unless it is a valid amount above zero.
    static func atomicAmount(_ value: String, decimalSeparator: String = Locale.current.decimalSeparator ?? ".") -> UInt64? {
        guard let atomic = try? usdtParseAmount(value: value.replacingOccurrences(of: decimalSeparator, with: ".")), atomic > 0 else {
            return nil
        }
        return atomic
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                UsdtAmountHeader(amount: amount.isEmpty ? "0" : amount)
                Spacer(minLength: 16)
                if let error {
                    BodySText(error, textColor: .brandAccent, kerning: 0, lineHeight: 20)
                        .padding(.bottom, 16)
                }
            }
            .frame(minHeight: 146, alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            Spacer(minLength: 34)
            NumberPad(type: .decimal, isDisabled: busy,
                      onDeleteLongPress: { amount = "" })
            { key in
                amount = NumberPadInputHandler.handleInput(key: key, current: amount, maxLength: 21, maxDecimals: 6)
            }
            .padding(.bottom, 36)
            CustomButton(title: t("common__continue"), isDisabled: !canContinue, isLoading: busy, titleKerning: 0, titleLineHeight: 20) {
                guard canContinue else { return }
                if let atomic = Self.atomicAmount(amount) {
                    amount = usdtFormatAmount(amount: atomic)
                }
                await onContinue()
            }
            .accessibilityIdentifier("UsdtDepositCreate")
        }
    }
}

@MainActor
func usdtDepositAmountMessage(_ error: Error, amount: String) -> String {
    if let error = error as? UsdtError, case let .DepositAmountOutOfRange(min, max) = error,
       let value = Decimal(string: amount)
    {
        if let min, let cents = Decimal(string: min), value < cents / 100 {
            return t("usdt__deposit_minimum", variables: ["amount": min.usdCents])
        }
        if let max, let cents = Decimal(string: max), value > cents / 100 {
            return t("usdt__deposit_maximum", variables: ["amount": max.usdCents])
        }
    }
    return UsdtWalletManager.message(for: error)
}
