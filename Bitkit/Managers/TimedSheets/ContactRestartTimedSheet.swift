import Foundation

struct ContactRestartTimedSheet: TimedSheetItem {
    let id = SheetID.contactRestart
    let priority = TimedSheetPriority.high
    let sheetItem: any SheetItem = ContactRestartSheetItem()
    var loss = PaykitAccountLoss.shared

    func shouldShow() async -> Bool {
        loss.asksUser
    }

    func onShown() {
        loss.userWasAsked()
    }

    func onDismissed() {}
}
