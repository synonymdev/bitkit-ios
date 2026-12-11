import Foundation

/// Top-level Pubky Market categories listed in the Shop's Market tab.
enum PubkyMarketCategory: String, CaseIterable, Identifiable {
    case all
    case fashion
    case electronics
    case home
    case art
    case collectibles
    case booksMedia = "books-media"
    case music
    case sports
    case beauty
    case toysGames = "toys-games"
    case jewelryWatches = "jewelry-watches"
    case other

    var id: String {
        rawValue
    }

    /// The Market taxonomy id, `nil` for all categories.
    var categoryId: String? {
        self == .all ? nil : rawValue
    }

    var title: String {
        switch self {
        case .all: t("other__shop__market__all")
        case .fashion: t("other__shop__market__fashion")
        case .electronics: t("other__shop__market__electronics")
        case .home: t("other__shop__market__home")
        case .art: t("other__shop__market__art")
        case .collectibles: t("other__shop__market__collectibles")
        case .booksMedia: t("other__shop__market__books_media")
        case .music: t("other__shop__market__music")
        case .sports: t("other__shop__market__sports")
        case .beauty: t("other__shop__market__beauty")
        case .toysGames: t("other__shop__market__toys_games")
        case .jewelryWatches: t("other__shop__market__jewelry_watches")
        case .other: t("other__shop__market__other")
        }
    }

    var iconName: String {
        switch self {
        case .all: "market-stack"
        case .fashion: "market-pedestrian"
        case .electronics: "market-monitor"
        case .home: "market-house"
        case .art: "market-image-square"
        case .collectibles: "market-medal"
        case .booksMedia: "market-book-open"
        case .music: "market-music-notes-simple"
        case .sports: "market-barbell"
        case .beauty: "market-eye-closed"
        case .toysGames: "market-game-controller"
        case .jewelryWatches: "market-diamond"
        case .other: "market-package"
        }
    }
}
