import BitkitCore
import LDKNode
import SwiftUI

struct ReportIssuePrefill: Hashable {
    let message: String
}

enum Route: Hashable {
    case savingsWallet
    case spendingWallet
    case hardwareWallet(walletId: String)
    case usdtWallet
    case usdtPayment(recipient: String, amount: String)
    case usdtActivity(transferId: String)
    case usdtDepositHistory
    case activityList
    case activityDetail(Activity)
    case activityExplorer(Activity)
    case buyBitcoin
    case contacts
    case contactsIntro
    case profile
    case profileIntro
    case pubkyChoice
    case createProfile
    case editProfile
    case transferIntro
    case fundingOptions
    case spendingIntro
    case spendingIntroHw(walletId: String)
    case spendingAmount
    case spendingAmountHw(walletId: String)
    case spendingHwSign(walletId: String)
    case spendingHwSigned
    case spendingConfirm
    case transferLearnMore
    case settingUp
    case fundManual(nodeUri: String?)
    case fundManualAmount(lnPeer: LnPeer)
    case fundManualConfirm(lnPeer: LnPeer, amountSats: UInt64)
    case fundManualSuccess
    case lnurlChannel(channelData: LnurlChannelData)
    case savingsIntro
    case savingsAvailability
    case savingsConfirm
    case savingsAdvanced
    case savingsProgress
    case scanner
    case support

    // Shop
    case shopIntro
    case shopDiscover
    case shopMain(page: String)

    /// Widgets
    case widgetsIntro

    // Support
    case reportIssue(ReportIssuePrefill? = nil)
    case appStatus

    // Settings
    // General/Interface
    case settings
    case languageSettings
    case currencySettings
    case unitSettings
    case tagSettings
    case widgetsSettings

    // General/Payments
    case transactionSpeedSettings
    case customSpeedSettings
    case quickpay
    case quickpayIntro
    case notifications
    case notificationsIntro
    case hardwareWalletsSettings

    // Security
    case dataBackups
    case reset
    case changePin

    // Advanced/Payments
    case coinSelection
    case addressTypePreference
    case connections
    case connectionDetail(channelId: String)
    case sparkConnectionDetail
    case sparkExitIntro
    case sparkExitQuote
    case sparkExitFunding
    case sparkExitPay
    case sparkExitConfirm
    case sparkExitProgress
    case sparkExitFeeBump
    case closeConnection(channel: ChannelDetails)
    case node
    case electrumSettings
    case rgsSettings
    case addressViewer
    case watchOnlyAccounts
    case devSettings

    // Dev settings
    case ldkDebug
    case vssDebug
    case probingTool
    case legacyRnRecovery
    case logs
    case trezor
}

extension Route {
    var isPubkyIdentityRoute: Bool {
        switch self {
        case .profile, .editProfile, .createProfile, .contacts:
            return true
        default:
            return false
        }
    }

    var isUsdtWalletRoute: Bool {
        switch self {
        case .usdtWallet, .usdtPayment, .usdtDepositHistory: true
        default: false
        }
    }
}

func resolveUsdtPaymentRoute(input: String, isEnabled: Bool = Env.isUsdtEnabled) throws -> Route? {
    let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let isPaymentURI = input.lowercased().hasPrefix("ethereum:")
    guard isPaymentURI || input.lowercased().hasPrefix("0x") else { return nil }
    guard isEnabled else { throw ScanHandlingError.unsupportedRequest }
    if !isPaymentURI {
        return try .usdtPayment(recipient: usdtValidateRecipient(value: input, destination: .arbitrum), amount: "")
    }
    let request = try usdtParsePaymentRequest(value: input)
    return .usdtPayment(recipient: request.recipient, amount: request.amount.map { usdtFormatAmount(amount: $0) } ?? "")
}

@MainActor
class NavigationViewModel: ObservableObject {
    @Published var path: [Route] = [] {
        didSet {
            if path != oldValue {
                pathGeneration += 1
            }
        }
    }

    /// Changes with every change to `path`, so leaving a screen and coming back is not the same visit.
    private(set) var pathGeneration = 0

    var currentRoute: Route? {
        path.last
    }

    var canGoBack: Bool {
        return !path.isEmpty
    }

    func navigate(_ route: Route) {
        path.append(route)
    }

    /// Pushes `route` only while the stack is still `expectedPath`, so a screen that awaited something before
    /// navigating doesn't reopen a flow the user left with Back meanwhile.
    func navigate(_ route: Route, from expectedPath: [Route]) {
        guard path == expectedPath else { return }
        path.append(route)
    }

    func navigateBack() {
        guard !path.isEmpty else { return }
        path.removeLast()
    }

    func returnToConnectionsAfterClosing(channelId: String, from expectedPath: [Route]) {
        guard path == expectedPath, path.count >= 2,
              case let .connectionDetail(detailChannelId) = path[path.count - 2], detailChannelId == channelId,
              case let .closeConnection(channel) = path[path.count - 1], channel.channelIdString == channelId
        else { return }

        var remainingPath = Array(path.dropLast(2))
        if remainingPath.last != .connections {
            remainingPath.append(.connections)
        }
        path = remainingPath
    }

    func reset() {
        path.removeAll()
    }

    /// Opens a started force transfer's progress right above the Spark connection screen it started from, so leaving
    /// progress returns there.
    func openSparkExitProgress() {
        if let index = path.lastIndex(of: .sparkConnectionDetail) {
            path = Array(path[...index])
        }
        path.append(.sparkExitProgress)
    }

    /// Opens Transfer to Savings for the wallet's balances now; see `navigateToTransferSavings(isSparkOnly:transfer:)`.
    func navigateToTransferSavings(wallet: WalletViewModel, transfer: TransferViewModel) {
        let spark = SparkManager.shared
        let isSparkOnly = Self.isSparkOnly(
            nodeLifecycleState: wallet.nodeLifecycleState,
            channels: wallet.channels,
            sparkSpendingSats: spark.isExiting ? 0 : spark.balanceSats
        )
        navigateToTransferSavings(isSparkOnly: isSparkOnly, transfer: transfer)
    }

    /// Opens Transfer to Savings, past Network Fee & Availability when only Spark's balance moves: it lands at once.
    func navigateToTransferSavings(isSparkOnly: Bool, transfer: TransferViewModel) {
        guard isSparkOnly else {
            navigate(.savingsAvailability)
            return
        }
        transfer.beginSavingsTransfer()
        navigate(.savingsConfirm)
    }

    /// Spark holds the whole spending balance: the node runs, its channels are loaded, and none is open.
    nonisolated static func isSparkOnly(nodeLifecycleState: NodeLifecycleState, channels: [ChannelDetails]?, sparkSpendingSats: UInt64) -> Bool {
        guard nodeLifecycleState == .running, let channels else { return false }
        return !channels.contains(where: \.isChannelReady) && sparkSpendingSats > 0
    }
}
