import BitkitCore
import SwiftUI

enum Bip39Error: Swift.Error {
    case invalidMnemonic
    case invalidEntropy
}

struct RestoreWalletView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var wallet: WalletViewModel

    @State private var words: [String] = Array(repeating: "", count: 12)
    @State private var bip39Passphrase = ""
    @State private var showingPassphrase = false
    @State private var isRestoringWallet = false
    @State private var firstFieldText: String = ""
    @FocusState private var focusedField: Int?
    @FocusState private var isPassphraseFocused: Bool

    private let wordCount = 12
    private let wordsPerColumn = 6

    private var isValidMnemonic: Bool {
        let currentWords = words[..<wordCount]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        // Check if we have the correct number of words
        guard currentWords.count == wordCount else {
            return false
        }

        do {
            try validateMnemonic(mnemonicPhrase: currentWords.joined(separator: " "))
            return true
        } catch {
            return false
        }
    }

    private var bip39Mnemonic: String {
        return words[..<wordCount]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private var validationError: Bip39Error? {
        let currentWords = words[..<wordCount]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        // Check if we have the correct number of words
        guard currentWords.count == wordCount else {
            return nil
        }

        // Check if all words are valid first
        let invalidWords = currentWords.filter { !isValidBip39Word(word: $0) }
        if !invalidWords.isEmpty {
            return .invalidMnemonic
        }

        // Now validate the full phrase
        do {
            try validateMnemonic(mnemonicPhrase: currentWords.joined(separator: " "))
            return nil
        } catch {
            return .invalidEntropy
        }
    }

    private var validationInfo: (message: String, color: Color)? {
        guard let error = validationError else { return nil }

        switch error {
        case .invalidMnemonic:
            // Check if it's invalid words or checksum
            let currentWords = words[..<wordCount]
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            let invalidWords = currentWords.filter { !isValidBip39Word(word: $0) }
            if !invalidWords.isEmpty {
                return (t("onboarding__restore_red_explain"), .textSecondary)
            } else {
                return (t("onboarding__restore_inv_checksum"), .redAccent)
            }
        case .invalidEntropy:
            return (t("onboarding__restore_inv_checksum"), .redAccent)
        }
    }

    private var currentFocusedWord: String {
        guard let focusedField else { return "" }
        if focusedField == 0 {
            return firstFieldText
        }
        return words[focusedField]
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { geometry in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        headerSection

                        Group {
                            wordInputSection
                            passphraseSection
                        }
                        .screenshotPreventMask(true)

                        validationSection
                        Spacer(minLength: 16)
                        buttonSection
                    }
                    .frame(minHeight: geometry.size.height)
                    .padding(.horizontal, 32)
                    .bottomSafeAreaPadding()
                }
                .accessibilityIdentifier("RestoreScrollView")
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    SeedQRCodeScannerView { mnemonic in
                        handleScannedMnemonic(mnemonic)
                    }
                } label: {
                    Image("scan")
                        .resizable()
                        .foregroundColor(.textPrimary)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel(t("onboarding__restore_scan_seedqr"))
                .accessibilityIdentifier("RestoreSeedQR")
            }
        }
        .safeAreaInset(edge: .bottom) {
            keyboardAccessory
        }
    }

    private var headerSection: some View {
        VStack(spacing: 0) {
            DisplayText(t("onboarding__restore_header"), accentColor: .blueAccent)
                .padding(.top, 40)
                .padding(.bottom, 14)

            BodyMText(t("onboarding__restore_phrase"))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var wordInputSection: some View {
        HStack(alignment: .top, spacing: 4) {
            // First column (1-6 or 1-12)
            VStack(spacing: 4) {
                ForEach(Array(0 ..< wordsPerColumn), id: \.self) { index in
                    SeedTextField(
                        index: index,
                        text: index == 0 ? $firstFieldText : $words[index],
                        isLastField: index == (wordsPerColumn * 2 - 1),
                        focusedField: $focusedField
                    )
                    .onChange(of: firstFieldText) { _, newValue in
                        if index == 0 && newValue.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
                            handlePastedWords(newValue)
                        } else if index == 0 {
                            words[index] = newValue
                        }
                    }
                }
            }

            // Second column (7-12 or 13-24)
            VStack(spacing: 4) {
                ForEach(Array(wordsPerColumn ..< (wordsPerColumn * 2)), id: \.self) { index in
                    SeedTextField(
                        index: index,
                        text: $words[index],
                        isLastField: index == (wordsPerColumn * 2 - 1),
                        focusedField: $focusedField
                    )
                }
            }
        }
        .padding(.top, 44)
    }

    @ViewBuilder
    private var passphraseSection: some View {
        if showingPassphrase {
            VStack(spacing: 16) {
                TextField(t("onboarding__restore_passphrase_placeholder"), text: $bip39Passphrase)
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .focused($isPassphraseFocused)
                    .padding(.top, 4)
                    .accessibilityIdentifier("PassphraseInput")

                BodySText(t("onboarding__restore_passphrase_meaning"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private var validationSection: some View {
        if let info = validationInfo {
            BodyMText(info.message, textColor: info.color, accentColor: .redAccent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 16)
        }
    }

    private var buttonSection: some View {
        HStack(spacing: 16) {
            if !showingPassphrase {
                CustomButton(
                    title: t("onboarding__advanced"),
                    variant: .secondary,
                    isDisabled: !isValidMnemonic
                ) {
                    showingPassphrase.toggle()
                    isPassphraseFocused = true
                }
                .accessibilityIdentifier("AdvancedButton")
            }

            CustomButton(
                title: showingPassphrase ? t("onboarding__restore_wallet") : t("onboarding__restore"),
                isDisabled: !isValidMnemonic,
                isLoading: isRestoringWallet
            ) {
                await restoreWallet()
            }
            .accessibilityIdentifier("RestoreButton")
        }
    }

    @ViewBuilder
    private var keyboardAccessory: some View {
        if focusedField != nil {
            SeedInputAccessory(currentWord: currentFocusedWord) { selectedWord in
                if let focusedField {
                    if focusedField == 0 {
                        firstFieldText = selectedWord
                    } else {
                        words[focusedField] = selectedWord
                    }

                    // Move to next field
                    if focusedField < words.count - 1 {
                        self.focusedField = focusedField + 1
                    } else {
                        self.focusedField = nil
                    }
                }
            }
        }
    }

    private func restoreWallet() async {
        guard !isRestoringWallet else { return }
        isRestoringWallet = true
        // Before the restore's flags are set, so an app closed during the wait leaves none behind for another wallet.
        do {
            try await StartupHandler.waitForPreviousWallet()
        } catch {
            isRestoringWallet = false
            app.toast(error)
            return
        }
        wallet.nodeLifecycleState = .initializing
        wallet.isRestoringWallet = true

        // Prevent settings changes from triggering backups before the actual restore runs
        BackupService.shared.setRestoring(true)

        // Suppress "Received" sheets for the historical txs the restore replays. Set here, before
        // the node is started, because startup sync begins as soon as the wallet exists - setting
        // it on the Get Started tap left a window where replayed txs could still pop a sheet. #588
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = UInt64(Date().timeIntervalSince1970)
        SettingsViewModel.shared.restoreSyncedBlockHeight = 0
        // No backup keeps which invoices Spark paid, so node sends of older invoices wait for Spark's list.
        LightningService.shared.markSparkHistoryUnseeded()

        // When restoring a wallet, monitor all address types to catch any existing funds
        SettingsViewModel.shared.monitorAllAddressTypes()

        do {
            _ = try await StartupHandler.restoreWallet(mnemonic: bip39Mnemonic, bip39Passphrase: bip39Passphrase)
            try wallet.setWalletExistsState()
        } catch {
            isRestoringWallet = false
            // The node never started, so no sync will lift the hold. Left in place it would silence
            // every later on-chain receive, across retries and relaunches. #588
            SettingsViewModel.shared.pendingRestoreActivitySeenSince = 0
            LightningService.shared.clearSparkRestore()
            BackupService.shared.setRestoring(false)
            app.toast(error)
        }
    }

    private func handlePastedWords(_ pastedText: String) {
        let pastedWords =
            pastedText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: .whitespaces)
                .filter { !$0.isEmpty }

        // Check if word count is valid
        guard pastedWords.count == wordCount else { return }

        // Update all fields
        for (index, word) in pastedWords.enumerated() {
            words[index] = word.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Clear the first field's temporary text
        firstFieldText = words[0]

        // Close the keyboard
        focusedField = nil
    }

    private func handleScannedMnemonic(_ mnemonic: String) {
        let scannedWords = mnemonic.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard scannedWords.count == wordCount else { return }

        words = scannedWords
        firstFieldText = scannedWords[0]
        focusedField = nil
    }
}

#Preview {
    NavigationStack {
        RestoreWalletView()
            .environmentObject(WalletViewModel())
            .environmentObject(AppViewModel())
    }
    .preferredColorScheme(.dark)
}
