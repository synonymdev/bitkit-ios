#if DEBUG
    import Paykit
    import SwiftUI

    /// The Allowances tab on its own, for `AllowancesUITests`: one allowance this wallet offered, still waiting for an
    /// answer, read through a fixture wallet.
    struct AllowancesUITestFixture: View {
        @State private var model = PaykitAllowancesModel(host: PaykitWalletAllowances(wallet: { FixtureAllowancesWallet() }))
        @State private var selected: PaykitAllowance?
        @StateObject private var contactsManager = ContactsManager()
        @StateObject private var currency = CurrencyViewModel()

        var body: some View {
            VStack(spacing: 8) {
                CaptionText(selected.map { "Selected \($0.record.hex)" } ?? "None selected")
                    .accessibilityIdentifier("AllowancesFixtureSelected")
                ScrollView {
                    AllowancesTab(model: model, selected: $selected)
                }
            }
            .padding(.horizontal, 16)
            .task { await model.load() }
            .environmentObject(contactsManager)
            .environmentObject(currency)
            .preferredColorScheme(.dark)
        }
    }

    /// Answers the Allowances reads with the fixture's one allowance; nothing else is called from the tab.
    private struct FixtureAllowancesWallet: PaykitAllowancesWallet {
        static let counterparty = "pubky7don8zi885feihpjsyx7t53srod6z1n4xjiyaaxucpqarm6sh85o"

        func allowances() async throws -> [AllowanceView] {
            try [AllowanceView(
                record: Data([1]), counterparty: PaykitWalletContacts.peer(Self.counterparty), allowanceId: "a1", role: .allower,
                proposedHere: true, terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), status: .proposed,
                executorAppId: nil, consented: false, confirmationNeeded: false, hold: AllowanceHold(noPointer: .init()), blocked: nil
            )]
        }

        func proposeExecutableAllowance(to _: Data, terms _: AllowanceTerms, userConfirmed _: Bool) async throws -> SentAllowance {
            throw CancellationError()
        }

        func acceptExecutableAllowance(record _: Data, userConfirmed _: Bool) async throws -> String {
            throw CancellationError()
        }

        func acceptAllowance(record _: Data) async throws -> String {
            throw CancellationError()
        }

        func rejectAllowance(record _: Data) async throws -> String {
            throw CancellationError()
        }

        func endAllowance(record _: Data) async throws -> String {
            throw CancellationError()
        }

        func confirmAllowanceExecutor(hold _: AllowanceHold, userConfirmed _: Bool) async throws {
            throw CancellationError()
        }

        func resumeAllowanceExecutor(record _: Data) async throws {}

        func reconcileAllowance(record _: Data) async throws -> AllowanceUsage? {
            nil
        }

        func ledgerAlarm() async throws -> DispatchAlarm? {
            nil
        }

        func catchUp() async throws {}
    }
#endif
