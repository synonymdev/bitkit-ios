import SwiftUI

struct SendUtxoSelectionView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var activities: ActivityListViewModel
    @Binding var navigationPath: [SendRoute]

    @State private var selectedUtxos: Set<OnchainOutpoint> = []
    @State private var utxoTags: [String: [String]] = [:] // Map UTXO txid to tags

    private var totalSelectedSats: UInt64 {
        pickedCoins.reduce(0) { $0 + $1.valueSats }
    }

    private var pickedCoins: [OnchainUtxo] {
        Self.picked(selectedUtxos, from: wallet.availableUtxos)
    }

    /// The coins behind the picked outpoints. One transaction can pay the wallet more than once, so its id does not name a coin.
    static func picked(_ outpoints: Set<OnchainOutpoint>, from coins: [OnchainUtxo]) -> [OnchainUtxo] {
        coins.filter { outpoints.contains($0.outpoint) }
    }

    private var totalRequiredSats: UInt64 {
        wallet.sendAmountSats ?? 0
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("wallet__selection_title"), showBackButton: true)

            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    Divider()

                    ForEach(wallet.availableUtxos, id: \.outpoint) { utxo in
                        UtxoRowView(
                            utxo: utxo,
                            tags: utxoTags[utxo.outpoint.txid] ?? [],
                            isSelected: selectedUtxos.contains(utxo.outpoint)
                        ) { isSelected in
                            if isSelected {
                                selectedUtxos.insert(utxo.outpoint)
                            } else {
                                selectedUtxos.remove(utxo.outpoint)
                            }
                        }

                        Divider()
                    }
                }
            }

            Spacer()

            // Bottom summary
            VStack(spacing: 8) {
                HStack {
                    CaptionMText(t("wallet__selection_total_required"))
                    Spacer()
                    BodyMSBText("\(formatSats(totalRequiredSats))", textColor: .textPrimary)
                }
                .frame(height: 40)

                Divider()

                HStack {
                    CaptionMText(t("wallet__selection_total_selected"))
                    Spacer()
                    BodyMSBText("\(formatSats(totalSelectedSats))", textColor: totalSelectedSats >= totalRequiredSats ? .greenAccent : .redAccent)
                }
                .frame(height: 40)
            }
            .padding(.bottom, 16)

            CustomButton(title: t("common__continue"), isDisabled: selectedUtxos.isEmpty || totalSelectedSats < totalRequiredSats) {
                do {
                    try await wallet.pickCoins(
                        pickedCoins,
                        address: app.scannedOnchainInvoice?.address,
                        isCurrentSend: { navigationPath.last == .utxoSelection }
                    )
                    navigationPath.append(.confirm)
                } catch is CancellationError {
                    return
                } catch {
                    Logger.error("Failed to read what the picked coins deliver: \(error)", context: "SendUtxoSelectionView")
                    app.toast(type: .error, title: t("other__try_again"), description: error.localizedDescription)
                }
            }
        }
        .padding(.horizontal, 16)
        .navigationBarHidden(true)
        .sheetBackground()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await loadUtxoTags()
        }
    }

    private func loadUtxoTags() async {
        guard let onchainActivities = activities.onchainActivities else { return }

        // Create a map of txId to activity for efficient lookup
        let activityMap = Dictionary(
            onchainActivities.compactMap { activity in
                if case let .onchain(onchainActivity) = activity {
                    return (onchainActivity.txId, onchainActivity)
                }
                return nil
            },
            uniquingKeysWith: { first, _ in first }
        )

        // Load tags for each UTXO that has a corresponding activity
        for utxo in wallet.availableUtxos {
            if let activity = activityMap[utxo.outpoint.txid] {
                do {
                    let tags = try await activities.getTagsForActivity(activity.id)
                    utxoTags[utxo.outpoint.txid] = tags
                } catch {
                    Logger.error(error, context: "Failed to load tags for a coin")
                    utxoTags[utxo.outpoint.txid] = []
                }
            }
        }
    }

    private func formatSats(_ sats: UInt64) -> String {
        ConvertedAmount.bitcoinDisplay(sats: sats, unit: currency.displayUnit).value
    }
}

struct UtxoRowView: View {
    let utxo: OnchainUtxo
    let tags: [String]
    let isSelected: Bool
    let onToggle: (Bool) -> Void

    @EnvironmentObject var currency: CurrencyViewModel

    var body: some View {
        VStack {
            HStack(spacing: 16) {
                // Left side - Numbers
                VStack(alignment: .leading, spacing: 4) {
                    BodyMSBText("₿ \(formatBtcAmount(utxo.valueSats))", textColor: .textPrimary)
                        .lineLimit(1)
                    CaptionBText("\(currency.symbol) \(formatUsdAmount(utxo.valueSats))", textColor: .textSecondary)
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)

                // Middle - Tags
                if !tags.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(Array(tags.prefix(2)), id: \.self) { tag in
                            Tag(tag)
                        }
                    }
                }

                Spacer()

                // Right side - Toggle switch
                Toggle(
                    "",
                    isOn: .init(
                        get: { isSelected },
                        set: { onToggle($0) }
                    )
                )
                .tint(Color.brandAccent)
                .padding(.trailing, 2)
                .fixedSize()
            }
        }
        .padding(.vertical, 16)
    }

    private func formatBtcAmount(_ sats: UInt64) -> String {
        ConvertedAmount.bitcoinDisplay(sats: sats, unit: currency.displayUnit).value
    }

    private func formatUsdAmount(_ sats: UInt64) -> String {
        if let converted = currency.convert(sats: sats) {
            return converted.formatted
        }
        return "0"
    }
}

extension Array {
    subscript(safe index: Index) -> Element? {
        return indices.contains(index) ? self[index] : nil
    }
}

#Preview {
    VStack {}.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.gray6)
        .sheet(
            isPresented: .constant(true),
            content: {
                NavigationStack {
                    SendAmountView(
                        navigationPath: .constant([]),
                        hwSend: HwSendCoordinator(walletId: nil)
                    )
                    .environmentObject(AppViewModel())
                    .environmentObject(WalletViewModel())
                    .environmentObject(CurrencyViewModel())
                    .environmentObject(SettingsViewModel.shared)
                    .environment(HwWalletManager())
                }
                .presentationDetents([.height(UIScreen.screenHeight - 120)])
            }
        )
        .preferredColorScheme(.dark)
}
