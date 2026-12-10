import SwiftUI

/// Category data structure
struct ShopCategory: Identifiable {
    let id = UUID()
    let title: String
    let route: String
    let iconName: String
}

/// Shop discover cards data
struct ShopCard: Identifiable {
    let id = UUID()
    let title: String
    let description: String
    let imageName: String
    let color: Color
    let destination: ShopCardDestination
    let accessibilityIdentifier: String
}

/// Bitrefill page of the Services card; Bitrefill has no subscriptions page, streaming is the closest.
private let servicesPage = "buy/streaming"

/// Destination of a Shop Overview card.
enum ShopCardDestination {
    case bitrefill(page: String)
    case pubkyMarket
}

enum ShopTab: String, CaseIterable, CustomStringConvertible {
    case overview
    case giftCards = "giftcards"
    case market
    case map

    var description: String {
        switch self {
        case .overview: t("other__shop__discover__tabs__overview")
        case .giftCards: t("other__shop__discover__tabs__gift_cards")
        case .market: t("other__shop__discover__tabs__market")
        case .map: t("other__shop__discover__tabs__map")
        }
    }

    /// Shared with Android's `Tab-<enum name>` test tags.
    var accessibilityIdentifier: String {
        "Tab-\(rawValue)"
    }
}

struct ShopDiscover: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel

    @State private var selectedTab: ShopTab = .overview
    @State private var marketPage: PubkyMarketPage?

    let navTitle = t("other__shop__discover__nav_title")

    /// Categories data
    private let categories: [ShopCategory] = [
        ShopCategory(title: "Apparel", route: "buy/apparel", iconName: "pedestrian"),
        ShopCategory(title: "Automobiles", route: "buy/automobiles", iconName: "car"),
        ShopCategory(title: "Cruises", route: "buy/cruises", iconName: "train"),
        ShopCategory(title: "Ecommerce", route: "buy/ecommerce", iconName: "shopping-cart"),
        ShopCategory(title: "Electronics", route: "buy/electronics", iconName: "printer"),
        ShopCategory(title: "Entertainment", route: "buy/entertainment", iconName: "headphones"),
        ShopCategory(title: "Experiences", route: "buy/experiences", iconName: "globe"),
        ShopCategory(title: "Flights", route: "buy/flights", iconName: "airplane"),
        ShopCategory(title: "Food", route: "buy/food", iconName: "storefront"),
        ShopCategory(title: "Food Delivery", route: "buy/food-delivery", iconName: "bicycle"),
        ShopCategory(title: "Games", route: "buy/games", iconName: "game-controller"),
        ShopCategory(title: "Gifts", route: "buy/gifts", iconName: "gift"),
        ShopCategory(title: "Groceries", route: "buy/groceries", iconName: "shopping-bag"),
        ShopCategory(title: "Health & Beauty", route: "buy/health-beauty", iconName: "heartbeat"),
        ShopCategory(title: "Home", route: "buy/home", iconName: "house"),
        ShopCategory(title: "Multi-Brand", route: "buy/multi-brand", iconName: "stack"),
        ShopCategory(title: "Pets", route: "buy/pets", iconName: "horse"),
        ShopCategory(title: "Restaurants", route: "buy/restaurants", iconName: "fork-knife"),
        ShopCategory(title: "Retail", route: "buy/retail", iconName: "storefront"),
        ShopCategory(title: "Streaming", route: "buy/streaming", iconName: "video-camera"),
        ShopCategory(title: "Travel", route: "buy/travel", iconName: "airplane"),
        ShopCategory(title: "VoIP", route: "buy/voip", iconName: "phone-call"),
    ]

    /// Featured cards data
    private let cards: [ShopCard] = [
        ShopCard(
            title: t("other__shop__discover__gift-cards__title"),
            description: t("other__shop__discover__gift-cards__description"),
            imageName: "gift-figure",
            color: .green24,
            destination: .bitrefill(page: "gift-cards"),
            accessibilityIdentifier: "ShopCard-giftcards"
        ),
        ShopCard(
            title: t("other__shop__discover__esims__title"),
            description: t("other__shop__discover__esims__description"),
            imageName: "globe-sphere",
            color: .yellow24,
            destination: .bitrefill(page: "esims"),
            accessibilityIdentifier: "ShopCard-esims"
        ),
        ShopCard(
            title: t("other__shop__discover__refill__title"),
            description: t("other__shop__discover__refill__description"),
            imageName: "phone",
            color: .purple24,
            destination: .bitrefill(page: "refill"),
            accessibilityIdentifier: "ShopCard-refill"
        ),
        ShopCard(
            title: t("other__shop__discover__travel__title"),
            description: t("other__shop__discover__travel__description"),
            imageName: "rocket2",
            color: .red24,
            destination: .bitrefill(page: "buy/travel"),
            accessibilityIdentifier: "ShopCard-travel"
        ),
        ShopCard(
            title: t("other__shop__discover__services__title"),
            description: t("other__shop__discover__services__description"),
            imageName: "subscription-clock",
            color: .blue24,
            destination: .bitrefill(page: servicesPage),
            accessibilityIdentifier: "ShopCard-services"
        ),
        ShopCard(
            title: t("other__shop__discover__market__title"),
            description: t("other__shop__discover__market__description"),
            imageName: "bag",
            color: .pubkyGreen24,
            destination: .pubkyMarket,
            accessibilityIdentifier: "ShopMarketCard"
        ),
    ]

    var body: some View {
        InsetHeaderScrollView(
            header: {
                VStack(spacing: 0) {
                    NavigationBar(title: navTitle)
                        .padding(.horizontal, 16)

                    SegmentedControl(
                        selectedTab: $selectedTab,
                        tabItems: ShopTab.allCases.map { TabItem($0, accessibilityIdentifier: $0.accessibilityIdentifier) }
                    )
                    .padding(.horizontal, 16)
                }
                .background(
                    ZStack {
                        BlurView()
                        LinearGradient(
                            gradient: Gradient(stops: [
                                .init(color: Color.black, location: 0.0),
                                .init(color: Color.black, location: 0.4),
                                .init(color: Color.black.opacity(0), location: 1.0),
                            ]),
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .ignoresSafeArea(edges: .top)
                )
                .compositingGroup()
                .shadow(color: Color.black.opacity(0.5), radius: 8, x: 0, y: 20)
            },
            content: {
                Group {
                    switch selectedTab {
                    case .overview:
                        overviewContent
                    case .giftCards:
                        giftCardsContent
                    case .market:
                        marketContent
                    case .map:
                        ShopWebView(url: Env.btcMapUrl)
                            .padding(.top, 16)
                            .padding(.horizontal, 16)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .swipeSegmentedTabs(selection: $selectedTab)
            },
            scrollModifier: ShopDiscoverScrollModifier(disableOuterScroll: selectedTab == .map)
        )
        .navigationBarHidden(true)
        .offlineOverlay(title: navTitle)
        // A link the Market hands to Bitkit (sign-in, payment) shows its sheet under this cover; close the tab first.
        .onChange(of: app.pendingDeepLinkURL) { _, url in
            if url != nil {
                marketPage = nil
            }
        }
        .fullScreenCover(item: $marketPage) { page in
            SafariView(url: page.url)
                .ignoresSafeArea()
        }
    }

    private var overviewContent: some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: 16),
                GridItem(.flexible(), spacing: 16),
            ],
            spacing: 16
        ) {
            ForEach(cards) { card in
                SuggestionCard(
                    title: card.title,
                    description: card.description,
                    imageName: card.imageName,
                    accentColor: card.color,
                    onTap: { open(card.destination) }
                )
                .accessibilityIdentifier(card.accessibilityIdentifier)
            }
        }
        .padding(.top, 16)
        .padding(.horizontal, 16)
    }

    private var giftCardsContent: some View {
        LazyVStack(spacing: 0) {
            ForEach(categories) { category in
                ShopCategoryRow(title: category.title, iconName: category.iconName) {
                    navigation.navigate(.shopMain(page: category.route))
                }
            }
        }
        .padding(.top, 16)
        .padding(.horizontal, 16)
    }

    private var marketContent: some View {
        LazyVStack(spacing: 0) {
            ForEach(PubkyMarketCategory.allCases) { category in
                ShopCategoryRow(title: category.title, iconName: category.iconName) {
                    openMarket(categoryId: category.categoryId)
                }
                .accessibilityIdentifier("MarketCategory-\(category.rawValue)")
            }
        }
        .padding(.top, 16)
        .padding(.horizontal, 16)
    }

    private func open(_ destination: ShopCardDestination) {
        switch destination {
        case let .bitrefill(page):
            navigation.navigate(.shopMain(page: page))
        case .pubkyMarket:
            openMarket(categoryId: nil)
        }
    }

    private func openMarket(categoryId: String?) {
        guard let url = PubkyMarketOrigin.url(categoryId: categoryId) else { return }
        marketPage = PubkyMarketPage(url: url)
    }
}

/// Disables the outer `InsetHeaderScrollView` vertical scroll on the map tab so `WKWebView` owns vertical panning.
private struct ShopDiscoverScrollModifier: ViewModifier {
    let disableOuterScroll: Bool

    func body(content: Content) -> some View {
        content.scrollDisabled(disableOuterScroll)
    }
}

// MARK: - Shop Category Row Component

struct ShopCategoryRow: View {
    let title: String
    let iconName: String
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    CircularIcon(icon: iconName, backgroundColor: .clear, size: 32)
                        .padding(.trailing, 8)

                    BodyMText(title, textColor: .textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Image("chevron")
                        .resizable()
                        .foregroundColor(.textSecondary)
                        .frame(width: 24, height: 24)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())

                Divider()
                    .padding(.vertical, 9)
            }
        }
        .buttonStyle(PlainButtonStyle())
    }
}

#Preview {
    NavigationStack {
        ShopDiscover()
            .environmentObject(NavigationViewModel())
            .environmentObject(AppViewModel())
    }
    .preferredColorScheme(.dark)
}
