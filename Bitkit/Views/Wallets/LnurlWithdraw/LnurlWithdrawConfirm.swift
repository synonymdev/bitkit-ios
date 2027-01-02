import SwiftUI

struct LnurlWithdrawConfirm: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel
    let onFailure: (UInt64) -> Void
    @State private var isLoading = false
    /// Closing the sheet clears the withdrawal while this screen still renders, so it keeps the amount it showed.
    @State private var shownAmountSats: UInt64 = 0
    /// This stay on Confirm. Back to Amount leaves it, so a callback from it cannot act on a Confirm shown again.
    @State private var visit = ConfirmScreenVisit()

    var displayAmountSats: UInt64 {
        guard let withdraw = app.lnurlWithdrawData else { return shownAmountSats }
        if withdraw.isFixedAmount {
            return withdraw.minWithdrawableSat
        }
        return wallet.lnurlWithdrawAmount ?? 0
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("wallet__lnurl_w_title"), showBackButton: true)

            MoneyStack(sats: Int(displayAmountSats), showSymbol: true, testIdPrefix: "WithdrawAmount")
                .padding(.top, 16)
                .padding(.bottom, 42)
                .onAppear { shownAmountSats = displayAmountSats }

            BodyMText(t("wallet__lnurl_w_text"))
                .frame(maxWidth: .infinity, alignment: .leading)

            Spacer()

            Image("transfer-figure")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: UIScreen.main.bounds.width * 0.8)
                .frame(maxHeight: 256)

            Spacer()

            CustomButton(title: t("wallet__lnurl_w_button"), isLoading: isLoading) {
                performWithdraw()
            }
            .accessibilityIdentifier("WithdrawConfirmButton")
        }
        .navigationBarHidden(true)
        .onAppear {
            // Back from Withdrawal Failed shows Confirm again: a retry from it owns its own result, while callbacks from
            // the earlier visit stay ignored
            if visit.isLeft {
                visit = ConfirmScreenVisit()
            }
        }
        .onDisappear { visit.leave() }
        .padding(.horizontal, 16)
        .sheetBackground()
    }

    /// Closes the sheet the withdrawal started from. A Send opened after the payer dismissed it is a new presentation, so
    /// a late callback cannot close it.
    static func hideOriginatingSheet(_ sheets: SheetViewModel, presentationID: UUID?) {
        guard let presentationID else { return }
        sheets.hideSheetIfActive(presentationID: presentationID, reason: "LNURL withdraw completed")
    }

    /// A late callback acts only on the withdrawal it belongs to. Going Back and scanning another one in the same Send
    /// starts a new send generation, whose screens the old result must neither close nor replace.
    static func isCurrentWithdrawal(startGeneration: UUID, generation: UUID) -> Bool {
        startGeneration == generation
    }

    /// Asks the service to pay an invoice made for the withdrawal; false when there is no room for it. The service accepts an
    /// invoice that can't be paid, and another payment can take the room while it is made, so the room is checked on both sides.
    /// That can wait, and a withdrawal the user left meanwhile isn't asked for: the next one can have the same link.
    static func withdraw(
        isCurrent: () -> Bool,
        hasRoom: () async throws -> Bool,
        makeInvoice: () async throws -> String,
        ask: (_ invoice: String) async throws -> Void
    ) async throws -> Bool {
        guard try await hasRoom() else { return false }
        guard isCurrent() else { throw CancellationError() }
        let invoice = try await makeInvoice()
        guard try await hasRoom() else { return false }
        guard isCurrent() else { throw CancellationError() }
        try await ask(invoice)
        return true
    }

    private var amountMsats: UInt64 {
        if let withdraw = app.lnurlWithdrawData, withdraw.isFixedAmount {
            return withdraw.maxWithdrawable
        }
        return displayAmountSats * Env.msatsPerSat
    }

    private func performWithdraw() {
        isLoading = true
        let presentationID = sheets.activeSheetConfiguration?.presentationID
        let startGeneration = app.sendStateGeneration
        let visit = visit
        let submittedAmountSats = displayAmountSats
        let amountMsats = amountMsats

        Task {
            do {
                guard let withdrawData = app.lnurlWithdrawData else {
                    throw NSError(domain: "LNURL", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing LNURL withdraw data"])
                }

                let isAsked = try await Self.withdraw(
                    isCurrent: {
                        !visit.isLeft && Self.isCurrentWithdrawal(startGeneration: startGeneration, generation: app.sendStateGeneration)
                    },
                    hasRoom: { try await app.hasRoomForWithdrawal(amountMsats: amountMsats) },
                    makeInvoice: {
                        try await wallet.createWithdrawalInvoice(
                            amountMsats: amountMsats, note: withdrawData.defaultDescription, expirySecs: 3600
                        )
                    },
                    ask: { try await LnurlHelper.handleLnurlWithdraw(params: withdrawData, invoice: $0) }
                )
                guard isAsked else {
                    isLoading = false
                    if !visit.isLeft, Self.isCurrentWithdrawal(startGeneration: startGeneration, generation: app.sendStateGeneration) {
                        app.showLnurlWithdrawNoCapacity()
                    }
                    return
                }

                await MainActor.run {
                    app.toast(
                        type: .info,
                        title: t("other__lnurl_withdr_success_title"),
                        description: t("other__lnurl_withdr_success_msg")
                    )
                    isLoading = false
                    if !visit.isLeft, Self.isCurrentWithdrawal(startGeneration: startGeneration, generation: app.sendStateGeneration) {
                        Self.hideOriginatingSheet(sheets, presentationID: presentationID)
                    }
                }

            } catch {
                await MainActor.run {
                    if !visit.isLeft, Self.isCurrentWithdrawal(startGeneration: startGeneration, generation: app.sendStateGeneration) {
                        onFailure(submittedAmountSats)
                    }
                    isLoading = false
                }
            }
        }
    }
}
