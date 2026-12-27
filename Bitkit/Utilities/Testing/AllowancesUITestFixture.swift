#if DEBUG
    import Paykit
    import SwiftUI

    /// The Allowances tab on its own, for `AllowancesUITests`, read through a fixture wallet.
    struct AllowancesUITestFixture: View {
        @State private var model: PaykitAllowancesModel
        @State private var selected: PaykitAllowance?
        @StateObject private var app = AppViewModel()
        @StateObject private var contactsManager = ContactsManager()
        @StateObject private var currency = CurrencyViewModel()
        @StateObject private var pubkyProfile = PubkyProfileManager()

        private let host: PaykitWalletAllowances
        private let wallet = FixtureAllowancesWallet()

        init() {
            let host = PaykitWalletAllowances(wallet: { FixtureAllowancesWallet() })
            self.host = host
            _model = State(initialValue: PaykitAllowancesModel(host: host))
        }

        var body: some View {
            VStack(spacing: 8) {
                CaptionText(selected.map { "Selected \($0.record.hex)" } ?? "None selected")
                    .accessibilityIdentifier("AllowancesFixtureSelected")
                ScrollView {
                    AllowancesTab(model: model) { selected = $0 }
                }
            }
            .padding(.horizontal, 16)
            .task {
                await host.readLedgerAlarm(wallet)
                await model.load()
            }
            .environmentObject(app)
            .environmentObject(contactsManager)
            .environmentObject(currency)
            .environmentObject(pubkyProfile)
            .environmentObject(SettingsViewModel.shared)
            .preferredColorScheme(.dark)
        }
    }

    /// Answers the Allowances reads: one allowance this wallet offered, still waiting for an answer, unless the launch
    /// arguments ask for one that a restore paused, or for none beside a ledger alarm. Nothing else is called from the tab.
    private struct FixtureAllowancesWallet: PaykitAllowancesWallet {
        static let counterparty = "pubky7don8zi885feihpjsyx7t53srod6z1n4xjiyaaxucpqarm6sh85o"

        private let isRestored = ProcessInfo.processInfo.arguments.contains("-allowances-restored")
        private let hasAlarm = ProcessInfo.processInfo.arguments.contains("-allowances-alarm")

        func allowances() async throws -> AllowanceList {
            guard !hasAlarm else { return AllowanceList(entries: [], leftOut: 0, neverOpen: 0, complete: true) }
            return try AllowanceList(entries: [AllowanceView(
                record: Data([1]), counterparty: PaykitWalletContacts.peer(Self.counterparty), allowanceId: "a1", role: .allower,
                proposedHere: true, terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000),
                acceptanceCreatedAtMs: nil, status: isRestored ? .accepted : .proposed, endNotRecorded: false, executorAppId: nil, consented: false,
                confirmationNeeded: isRestored, hold: AllowanceHold(noPointer: .init()), resumeNeeded: isRestored, totals: nil, blocked: nil
            )], leftOut: 0, neverOpen: 0, complete: true)
        }

        func appId() async throws -> Data {
            Data([7])
        }

        func stopWaitingForDispatch() {}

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

        func messageDelivery(msgId _: String) async throws -> MessageDelivery? {
            nil
        }

        func confirmAllowanceExecutor(hold _: AllowanceHold, userConfirmed _: Bool) async throws {
            throw CancellationError()
        }

        func resumeAllowanceExecutor(record _: Data) async throws {}

        func allowanceResume(record: Data) async throws -> AllowanceResume {
            .offered(offer: AllowanceResumeOffer(
                record: record, usage: AllowanceUsage(lifetime: "0", periods: [], reserved: 0, spent: 0, released: 0),
                confirmsAllowance: true, token: AllowanceResumeToken(noPointer: .init())
            ))
        }

        func confirmAllowanceResume(token _: AllowanceResumeToken, userConfirmed _: Bool) async throws -> ResumeOutcome {
            throw CancellationError()
        }

        func ledgerAlarm() async throws -> DispatchAlarm? {
            hasAlarm ? .rollback(reason: "fixture") : nil
        }

        func catchUp() async throws -> PaykitFeedReadEnd {
            .complete
        }
    }
#endif
