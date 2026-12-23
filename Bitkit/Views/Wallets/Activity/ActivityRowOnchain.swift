import BitkitCore
import SwiftUI

struct ActivityRowOnchain: View {
    let item: OnchainActivity
    let feeEstimates: FeeRates?
    private let assignedContact: PubkyContact?
    /// Redraws the row when the contact's name or avatar changes, which `contact`'s equality doesn't see.
    private let contactLook: PubkyContact.Look?
    let titleOverride: String?

    init(
        item: OnchainActivity, feeEstimates: FeeRates?, contact: PubkyContact? = nil, titleOverride: String? = nil, isCpfpChild: Bool = false
    ) {
        self.item = item
        self.feeEstimates = feeEstimates
        assignedContact = contact
        contactLook = contact?.look
        self.titleOverride = titleOverride
        _isCpfpChild = State(initialValue: isCpfpChild)
    }

    @State private var isCpfpChild: Bool

    /// As on the detail screen, the fee of a boost is no payment with its contact.
    var contact: PubkyContact? {
        isCpfpChild ? nil : assignedContact
    }

    private var amountPrefix: String {
        return item.txType == .sent ? "-" : "+"
    }

    private var amount: Int {
        if item.txType == .sent {
            return Int(item.value + item.fee)
        } else {
            return Int(item.value)
        }
    }

    private var feeDescription: String {
        TransactionSpeed.getFeeTierLocalized(feeRate: item.feeRate, feeEstimates: feeEstimates, variant: .shortDescription)
    }

    var status: String {
        if let titleOverride, !isCpfpChild {
            return titleOverride
        }

        if item.isTransfer {
            return item.confirmed ? t("wallet__activity_transfer") : t("wallet__activity_transferring")
        }
        if isCpfpChild {
            return t("wallet__activity_boost_fee")
        }
        if item.isBoosted && !item.confirmed {
            return t("wallet__activity_boosting")
        }
        return item.txType == .sent ? t("wallet__activity_sent") : t("wallet__activity_received")
    }

    private var description: String {
        if !item.doesExist {
            return t("wallet__activity_removed")
        }

        if isCpfpChild {
            return t("wallet__activity_boost_fee_description")
        }

        if item.isTransfer {
            switch item.txType {
            case .sent:
                return item.confirmed ?
                    t("wallet__activity_transfer_spending_done") :
                    t("wallet__activity_transfer_spending_pending", variables: ["duration": feeDescription])
            case .received:
                return item.confirmed ?
                    t("wallet__activity_transfer_savings_done") :
                    t("wallet__activity_transfer_savings_pending", variables: ["duration": feeDescription])
            }
        } else {
            if item.confirmed {
                return DateFormatterHelpers.getActivityItemDate(item.timestamp)
            } else {
                return t("wallet__activity_confirms_in", variables: ["feeRateDescription": feeDescription])
            }
        }
    }

    var body: some View {
        ActivityRowContent(title: status, subtitle: description, receiptPayment: item.txType == .received ? item.txId : nil) {
            if let contact {
                PubkyContactAvatar(contact: contact, size: 40)
            } else {
                ActivityIcon(activity: .onchain(item), size: 40, isCpfpChild: isCpfpChild, context: .row)
            }
        } amount: {
            MoneyCell(sats: amount, prefix: amountPrefix, enableHide: true)
        }
        .task {
            isCpfpChild = await CoreService.shared.activity.isCpfpChildTransaction(txId: item.txId, walletId: item.walletId)
        }
    }
}
