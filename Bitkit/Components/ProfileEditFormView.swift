import SwiftUI

struct ProfileEditFormView<Avatar: View>: View {
    enum DeleteActionStyle {
        case buttonWithIcon(icon: String = "trash", isSystemIcon: Bool = false)
        case textOnly
    }

    let navigationTitle: String
    @Binding var name: String
    @Binding var bio: String
    @Binding var links: [ProfileLinkInput]
    @Binding var tags: [String]

    let publicKey: String
    let publicKeyLabel: String
    var bioLabel: String = t("profile__create_bio_label")
    let bioPlaceholder: String
    let isSaving: Bool
    var maxLinks: Int?
    /// Whether links must be http(s), as social v1 profiles require; contact links accept any text.
    var webLinksOnly = false
    /// Links pubky.app would refuse, by index, shown under each link; any of them blocks the save.
    var linkErrors: [Int: PubkyAppLinkError] = [:]
    /// Whether the name can be saved; contact edits accept any non-empty name.
    var isNameValid: (String) -> Bool = { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    let footerNote: String?
    let deleteLabel: String?
    var deleteSectionCaption: String = t("profile__edit_delete_section")
    let deleteActionStyle: DeleteActionStyle
    let onSave: () async -> Void
    let onCancel: () -> Void
    let onDelete: (() -> Void)?
    @ViewBuilder let avatar: () -> Avatar

    @Environment(KeyboardManager.self) private var keyboard
    @Environment(\.isEnabled) private var isEnabled

    @State private var showAddLinkSheet = false
    @FocusState private var isBioFocused: Bool
    @State private var showAddTagSheet = false

    var body: some View {
        ZStack(alignment: .bottom) {
            InsetHeaderScrollView(
                header: {
                    NavigationBar(title: navigationTitle)
                        .padding(.horizontal, 16)
                },
                content: {
                    formContent
                },
                scrollModifier: DismissKeyboardOnScroll()
            )

            if !keyboard.isPresented {
                footerBar
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) { notification in
            // Disabled text fields take no focus, but the Tab key of a hardware keyboard still reaches the bio's `TextEditor`.
            guard !isEnabled else { return }
            (notification.object as? UITextView)?.resignFirstResponder()
        }
        .sheet(isPresented: $showAddLinkSheet, onDismiss: dismissKeyboard) {
            AddLinkSheet(webLinksOnly: webLinksOnly) { label, url in
                links.append(ProfileLinkInput(label: label, url: url))
            }
        }
        .sheet(isPresented: $showAddTagSheet, onDismiss: dismissKeyboard) {
            AddProfileTagSheet { tag in
                tags.append(tag)
            }
        }
    }

    private var formContent: some View {
        VStack(spacing: 0) {
            VStack(spacing: 32) {
                avatar()

                ProfileNameField(name: $name, accessibilityId: "ProfileEditName")

                CustomDivider()

                pubkyKeySection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 32)

            VStack(alignment: .leading, spacing: 16) {
                CustomDivider()

                bioSection

                CustomDivider()

                linksSection

                CustomDivider()

                tagsSection

                if let footerNote {
                    CustomDivider()

                    footnoteSection(footerNote)
                }

                if let deleteLabel, let onDelete {
                    CustomDivider()

                    deleteSection(label: deleteLabel, action: onDelete)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, ScreenLayout.floatingFooterClearance + 16)
        .background {
            // On the background rather than the ScrollView, so taps on multi-line fields don't resign them
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    dismissKeyboard()
                }
        }
    }

    // MARK: - Pubky Key Section

    private var pubkyKeySection: some View {
        VStack(spacing: 8) {
            CaptionMText(publicKeyLabel, textColor: .white64)

            BodyMSBText(publicKey, textColor: .white)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    // MARK: - Bio Section

    private var bioSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(bioLabel, textColor: .white64)

            NoteTextEditor(
                text: $bio,
                placeholder: bioPlaceholder,
                testIdentifier: "ProfileEditBio",
                isFocused: $isBioFocused,
                minHeight: 60,
                maxHeight: 120,
                backgroundColor: .white10,
                allowsLineBreaks: true
            )
        }
    }

    // MARK: - Links Section

    private var linksSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(links.indices, id: \.self) { index in
                linkRow(index: index)
            }

            if maxLinks.map({ links.count < $0 }) ?? true {
                IconActionButton(
                    icon: "link",
                    isSystemIcon: true,
                    title: t("profile__create_add_link"),
                    accessibilityId: "ProfileEditAddLink"
                ) {
                    dismissKeyboard()
                    showAddLinkSheet = true
                }
            }
        }
    }

    @ViewBuilder
    private func linkRow(index: Int) -> some View {
        let link = links[index]

        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(link.label, textColor: .white64)

            HStack {
                ZStack(alignment: .leading) {
                    if link.url.isEmpty {
                        SwiftUI.Text(t("profile__add_link_url_placeholder"))
                            .foregroundColor(.white32)
                            .font(.custom(Fonts.semiBold, size: 15))
                    }

                    SwiftUI.TextField(
                        "",
                        text: Binding(
                            get: { links[index].url },
                            set: { links[index].url = $0 }
                        )
                    )
                    .font(.custom(Fonts.semiBold, size: 15))
                    .foregroundColor(.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("ProfileEditLink_\(index)")
                }

                Spacer()

                Button {
                    links.remove(at: index)
                } label: {
                    Image("trash")
                        .resizable()
                        .scaledToFit()
                        .foregroundColor(.white50)
                        .frame(width: 16, height: 16)
                }
                .accessibilityIdentifier("ProfileEditLinkRemove_\(index)")
                .accessibilityLabel(t("common__delete"))
            }
            .padding(16)
            .background(Color.white10)
            .cornerRadius(8)

            if let linkError = linkErrors[index] {
                BodySText(linkError.rowMessage, textColor: .redAccent)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ProfileEditLinkError_\(index)")
            }
        }
    }

    // MARK: - Delete Section

    private func deleteSection(label: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(deleteSectionCaption, textColor: .white64)

            switch deleteActionStyle {
            case let .buttonWithIcon(icon, isSystemIcon):
                IconActionButton(
                    icon: icon,
                    isSystemIcon: isSystemIcon,
                    title: label,
                    tint: .brandAccent,
                    accessibilityId: "ProfileEditDelete",
                    action: action
                )
            case .textOnly:
                Button(action: action) {
                    HStack {
                        BodySSBText(label, textColor: .redAccent)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .accessibilityIdentifier("ProfileEditDelete")
    }

    // MARK: - Footnote Section

    private func footnoteSection(_ note: String) -> some View {
        BodySText(note, textColor: .white64)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Tags Section

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("profile__create_tags_label"), textColor: .white64)

            if !tags.isEmpty {
                WrappingHStack(spacing: 8) {
                    ForEach(tags, id: \.self) { tag in
                        Tag(tag, icon: .close, onDelete: {
                            tags.removeAll { $0 == tag }
                        })
                    }
                }
            }

            IconActionButton(
                icon: "tag",
                title: t("profile__create_add_tag"),
                accessibilityId: "ProfileEditAddTag"
            ) {
                dismissKeyboard()
                showAddTagSheet = true
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: 16) {
            CustomButton(title: t("common__cancel"), variant: .secondary) {
                onCancel()
            }
            .accessibilityIdentifier("ProfileEditCancel")

            CustomButton(
                title: t("common__save"),
                isLoading: isSaving
            ) {
                await onSave()
            }
            .accessibilityIdentifier("ProfileEditSave")
            .disabled(!isNameValid(name) || !linkErrors.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 16)
        .background(
            LinearGradient(colors: [.customBlack.opacity(0), .customBlack], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

private struct DismissKeyboardOnScroll: ViewModifier {
    func body(content: Content) -> some View {
        content.scrollDismissesKeyboard(.interactively)
    }
}
