import BitkitCore
import SwiftUI

struct ContactActivityView: View {
    @Environment(UsdtWalletManager.self) private var usdt
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var activityList: ActivityListViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var feeEstimatesManager: FeeEstimatesManager

    let publicKey: String

    @State private var activities: [Activity] = []
    @State private var isLoading = true
    @State private var hasError = false
    @State private var contactName = ""
    @State private var reloads = 0

    private var contactTransfers: [UsdtTransfer] {
        guard PaykitFeatureFlags.isUIEnabled else { return [] }
        return PaykitUsdtContacts.live.transfers(usdt.transfers, with: publicKey, of: pubkyProfile.publicKeyForDisplay)
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("wallet__activity"))
                .padding(.horizontal, 16)

            if isLoading {
                loadingContent
            } else if hasError {
                errorContent
            } else {
                let rows = WalletActivity.grouped(WalletActivity.merged(activities, contactTransfers))
                if rows.isEmpty {
                    emptyContent
                } else {
                    activityContent(rows)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .task(id: reloads) {
            // A newer reload cancels this one, so a late answer never overwrites a newer list.
            if reloads == 0 {
                resolveContactName(in: contactsManager.contacts)
            }
            await loadActivities(showLoading: reloads == 0 || activities.isEmpty)
        }
        .onReceive(activityList.activitiesChangedPublisher) { _ in
            reloads += 1
        }
        // @Published sends before it stores, so the name comes from the list sent, not the one still stored.
        .onReceive(contactsManager.$contacts) { contacts in
            resolveContactName(in: contacts)
        }
    }

    private func activityContent(_ rows: [WalletActivity.GroupItem]) -> some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(Array(rows.enumerated()), id: \.element) { index, groupItem in
                    switch groupItem {
                    case let .header(title):
                        CaptionMText(title)
                            .frame(height: 34, alignment: .bottom)

                    case let .activity(.usdt(transfer)):
                        WalletActivityRow(item: .usdt(transfer))
                            .accessibilityIdentifier("ContactActivity-\(index)")

                    case let .activity(.bitcoin(activity)):
                        NavigationLink(value: Route.activityDetail(activity)) {
                            ActivityRow(
                                item: activity,
                                feeEstimates: feeEstimatesManager.estimates,
                                contact: activityContact,
                                showContactAvatar: false
                            )
                        }
                        .accessibilityIdentifier("ContactActivity-\(index)")
                    }
                }
            }
            .padding(.horizontal, 16)
            .bottomSafeAreaPadding()
        }
    }

    private var loadingContent: some View {
        VStack {
            Spacer()
            ActivityIndicator(size: 32)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyContent: some View {
        VStack(spacing: 16) {
            Spacer()
            BodyMText(t("wallet__activity_no"))
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var errorContent: some View {
        VStack(spacing: 16) {
            Spacer()
            BodyMText(t("wallet__activity_error_load_failed"))
            CustomButton(title: t("common__retry"), variant: .secondary, size: .small) {
                reloads += 1
            }
            .fixedSize()
            .accessibilityIdentifier("ContactActivityRetry")
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var activityContact: PubkyContact {
        Self.contactForActivity(publicKey: publicKey, savedName: contactName)
    }

    static func contactForActivity(publicKey: String, savedName: String) -> PubkyContact {
        PubkyContact(
            publicKey: publicKey,
            profile: PubkyProfile(
                publicKey: publicKey,
                name: activityContactName(savedName: savedName, publicKey: publicKey),
                bio: "",
                imageUrl: nil,
                links: [],
                status: nil
            )
        )
    }

    private static func activityContactName(savedName: String, publicKey: String) -> String {
        if !savedName.isEmpty {
            return savedName
        }

        return PubkyPublicKeyFormat.displayTruncated(publicKey)
    }

    private func resolveContactName(in contacts: [PubkyContact]) {
        contactName = Self.savedName(of: publicKey, in: contacts)
    }

    static func savedName(of publicKey: String, in contacts: [PubkyContact]) -> String {
        contacts.first(where: { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) })?.displayName ?? ""
    }

    private func loadActivities(showLoading: Bool) async {
        if showLoading {
            isLoading = true
        }
        defer {
            // A cancelled load leaves the flag to the reload that replaced it.
            if showLoading, !Task.isCancelled {
                isLoading = false
            }
        }

        do {
            let loaded = try await activityList.contactActivities(publicKey: publicKey)
            guard !Task.isCancelled else { return }
            activities = loaded
            hasError = false
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            Logger.error(error, context: "ContactActivityView")
            if showLoading || activities.isEmpty {
                activities = []
                hasError = true
            } else {
                hasError = false
            }
            app.toast(type: .error, title: t("wallet__activity_error_load_failed"))
        }
    }
}
