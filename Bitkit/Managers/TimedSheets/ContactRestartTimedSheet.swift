import Foundation

struct ContactRestartTimedSheet: TimedSheetItem {
    let id = SheetID.contactRestart
    let priority = TimedSheetPriority.high
    let sheetItem: any SheetItem = ContactRestartSheetItem()
    /// The server can lose the account a second time.
    let canShowAgain = true
    var loss = PaykitAccountLoss.shared

    func shouldShow() async -> Bool {
        loss.asksUser
    }

    func onShown() {
        loss.userWasAsked()
    }

    func onDismissed() {}
}
