import SwiftUI

struct TabItem<T: Hashable & CustomStringConvertible> {
    let tab: T
    /// Shown in place of the tab's own description, for a tab whose name depends on what it shows.
    let label: String?
    let activeColor: Color?
    let badge: Int?
    let accessibilityIdentifier: String?

    init(_ tab: T, label: String? = nil, activeColor: Color? = nil, badge: Int? = nil, accessibilityIdentifier: String? = nil) {
        self.tab = tab
        self.label = label
        self.activeColor = activeColor
        self.badge = badge
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    var title: String {
        label ?? tab.description
    }

    var resolvedAccessibilityIdentifier: String {
        accessibilityIdentifier ?? "Tab-\((label ?? LocalizationHelper.inEnglish { tab.description }).lowercased())"
    }
}

struct SegmentedControl<T: Hashable & CustomStringConvertible>: View {
    @Binding var selectedTab: T
    private let tabItems: [TabItem<T>]
    private let defaultActiveColor: Color
    private let inactiveColor: Color?
    private let labelKerning: CGFloat
    private let labelLineHeight: CGFloat?
    @Namespace private var underlineNamespace

    init(
        selectedTab: Binding<T>,
        tabs: [T],
        activeColor: Color = .textPrimary,
        inactiveColor: Color? = nil,
        labelKerning: CGFloat = 0.4,
        labelLineHeight: CGFloat? = nil
    ) {
        _selectedTab = selectedTab
        tabItems = tabs.map { TabItem($0) }
        defaultActiveColor = activeColor
        self.inactiveColor = inactiveColor
        self.labelKerning = labelKerning
        self.labelLineHeight = labelLineHeight
    }

    init(
        selectedTab: Binding<T>,
        tabItems: [TabItem<T>],
        defaultActiveColor: Color = .textPrimary,
        inactiveColor: Color? = nil,
        labelKerning: CGFloat = 0.4,
        labelLineHeight: CGFloat? = nil
    ) {
        _selectedTab = selectedTab
        self.tabItems = tabItems
        self.defaultActiveColor = defaultActiveColor
        self.inactiveColor = inactiveColor
        self.labelKerning = labelKerning
        self.labelLineHeight = labelLineHeight
    }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(tabItems, id: \.tab) { tabItem in
                Button(action: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedTab = tabItem.tab
                    }
                }) {
                    VStack(spacing: 8) {
                        // A hidden copy of the badge balances the visible one, so the label stays
                        // centred in its tab with the badge just after it. Every tab reserves the
                        // badge height so the underlines stay level.
                        HStack(spacing: 8) {
                            badge(for: tabItem)
                                .hidden()
                            CaptionBText(
                                tabItem.title,
                                textColor: selectedTab == tabItem.tab ? .white : inactiveColor ?? .secondary,
                                kerning: labelKerning, lineHeight: labelLineHeight
                            )
                            badge(for: tabItem)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: labelLineHeight ?? 20)
                        ZStack {
                            Rectangle()
                                .frame(height: 2)
                                .foregroundColor(inactiveColor ?? .white64)

                            if selectedTab == tabItem.tab {
                                Rectangle()
                                    .frame(height: 2)
                                    .foregroundColor(tabItem.activeColor ?? defaultActiveColor)
                                    .matchedGeometryEffect(id: "underline", in: underlineNamespace)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityIdentifier(tabItem.resolvedAccessibilityIdentifier)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 36)
    }

    @ViewBuilder
    private func badge(for tabItem: TabItem<T>) -> some View {
        if let badge = tabItem.badge, badge > 0 {
            CaptionBText("\(badge)", textColor: .white)
                .frame(minWidth: 20, minHeight: 20)
                .background(Color.brandAccent)
                .clipShape(Circle())
                .accessibilityLabel(tPlural("wallet__payment_requests_count", arguments: ["count": badge]))
        }
    }
}
