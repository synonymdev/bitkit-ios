import BitkitCore
import SwiftUI

struct ActivityRow: View {
    let item: Activity
    let feeEstimates: FeeRates?
    let contact: PubkyContact?
    /// Redraws the row when the contact's name or avatar changes, which `contact`'s equality doesn't see.
    private let contactLook: PubkyContact.Look?
    let titleOverride: String?
    let showContactAvatar: Bool

    init(item: Activity, feeEstimates: FeeRates?, contact: PubkyContact? = nil, titleOverride: String? = nil, showContactAvatar: Bool = true) {
        self.item = item
        self.feeEstimates = feeEstimates
        self.contact = contact
        contactLook = contact?.look
        self.titleOverride = titleOverride
        self.showContactAvatar = showContactAvatar
    }

    private var rowTitleOverride: String? {
        if let titleOverride {
            return titleOverride
        }

        return contactTitle
    }

    private var contactTitle: String? {
        guard let contact else { return nil }

        let txType: PaymentType
        switch item {
        case let .lightning(lightning):
            guard lightning.status == .succeeded else {
                return nil
            }
            txType = lightning.txType

        case let .onchain(onchain):
            guard onchain.doesExist,
                  !onchain.isTransfer,
                  !(onchain.isBoosted && !onchain.confirmed)
            else {
                return nil
            }
            txType = onchain.txType
        }

        switch txType {
        case .sent:
            return t("contacts__activity_sent_to", variables: ["name": contact.displayName])
        case .received:
            return t("contacts__activity_received_from", variables: ["name": contact.displayName])
        }
    }

    private var rowContactAvatar: PubkyContact? {
        guard showContactAvatar, contactTitle != nil else {
            return nil
        }

        return contact
    }

    var body: some View {
        ActivityRowContainer {
            switch item {
            case let .lightning(activity):
                ActivityRowLightning(item: activity, contact: rowContactAvatar, titleOverride: rowTitleOverride)
            case let .onchain(activity):
                ActivityRowOnchain(item: activity, feeEstimates: feeEstimates, contact: rowContactAvatar, titleOverride: rowTitleOverride)
            }
        }
    }
}

struct ActivityRowContainer<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content().padding(16).background(Color.gray6).cornerRadius(16)
    }
}

struct ActivityRowContent<Icon: View, Amount: View>: View {
    let title: String
    let subtitle: String
    var textKerning: CGFloat = 0.4
    var titleLineHeight: CGFloat?
    var subtitleLineHeight: CGFloat?
    var textSpacing: CGFloat = 2
    var stacked = false
    var receiptPayment: String?
    @ViewBuilder var icon: () -> Icon
    @ViewBuilder var amount: () -> Amount

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16)) : AnyLayout(HStackLayout(spacing: 16))
        layout {
            icon()
            VStack(alignment: .leading, spacing: textSpacing) {
                BodyMSBText(title, kerning: textKerning, lineHeight: titleLineHeight).lineLimit(stacked ? nil : 1)
                if let receiptPayment, PaykitReceipts.shared.state(receiptPayment) != nil {
                    // Side by side where both fit, else the receipt line whole below the date.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            subtitleText
                            CaptionBText("·", kerning: textKerning)
                            PaykitReceiptStatusLine(payment: receiptPayment)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            subtitleText
                            PaykitReceiptStatusLine(payment: receiptPayment)
                        }
                    }
                } else {
                    subtitleText
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if !stacked {
                Spacer(minLength: 0)
            }
            amount()
        }
        .frame(maxWidth: stacked ? .infinity : nil, alignment: .leading)
    }

    private var subtitleText: some View {
        CaptionBText(subtitle, kerning: textKerning, lineHeight: subtitleLineHeight).lineLimit(stacked ? nil : 1)
    }
}

enum WalletActivity: Hashable {
    case bitcoin(Activity)
    case usdt(UsdtTransfer)

    enum GroupItem: Hashable {
        case header(String)
        case activity(WalletActivity)
    }

    var timestamp: UInt64 {
        switch self {
        case let .bitcoin(.lightning(item)): item.timestamp
        case let .bitcoin(.onchain(item)): item.timestamp
        case let .usdt(item): item.timestamp
        }
    }

    static func merged(_ bitcoin: [Activity], _ usdt: [UsdtTransfer]) -> [WalletActivity] {
        (bitcoin.map(Self.bitcoin) + usdt.map(Self.usdt)).sorted { $0.timestamp > $1.timestamp }
    }

    static func grouped(_ activities: [WalletActivity]) -> [GroupItem] {
        let calendar = Calendar.current
        let now = Date()
        let today = calendar.startOfDay(for: now)
        let boundaries = [
            today,
            calendar.date(byAdding: .day, value: -1, to: today) ?? today,
            calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? today,
            calendar.dateInterval(of: .month, for: now)?.start ?? today,
            calendar.dateInterval(of: .year, for: now)?.start ?? today,
        ]
        var result: [GroupItem] = []
        var groupStart = Date.distantFuture
        for activity in activities {
            let date = Date(timeIntervalSince1970: TimeInterval(activity.timestamp))
            if result.isEmpty || date < groupStart {
                groupStart = boundaries.first { date >= $0 }
                    ?? calendar.dateInterval(of: .year, for: date)?.start ?? date
                result.append(.header(DateFormatterHelpers.getActivityGroupHeader(for: min(date, now))))
            }
            result.append(.activity(activity))
        }
        return result
    }
}

struct WalletActivityRow: View {
    let item: WalletActivity
    @EnvironmentObject private var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var settings: SettingsViewModel

    var body: some View {
        switch item {
        case let .bitcoin(activity):
            NavigationLink(value: Route.activityDetail(activity)) {
                ActivityRow(item: activity, feeEstimates: feeEstimatesManager.estimates,
                            contact: PaykitFeatureFlags.isUIEnabled ? activity.contact(in: contactsManager.contacts) : nil)
            }
        case let .usdt(transfer):
            NavigationLink(value: Route.usdtActivity(transferId: transfer.id)) {
                UsdtActivityRow(transfer: transfer, hideBalance: settings.hideBalance)
            }
        }
    }
}
