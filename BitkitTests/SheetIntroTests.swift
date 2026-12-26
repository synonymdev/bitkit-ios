@testable import Bitkit
import SwiftUI
import XCTest

@MainActor
final class SheetIntroTests: XCTestCase {
    /// The longest text of these sheets, whose end says what the user has to do afterwards.
    private static let restart = (
        nav: "other__contact_restart__nav_title", title: "other__contact_restart__title", description: "other__contact_restart__text",
        go: "other__contact_restart__continue", cancel: "common__later"
    )
    /// The one with the longest button.
    private static let forceTransfer = (
        nav: "lightning__force_nav_title", title: "lightning__force_title", description: "lightning__force_text", go: "lightning__force_button",
        cancel: "common__cancel"
    )

    /// A large sheet on the smallest phone, above the padding at its bottom.
    private static let smallestSheet = CGRect(x: 0, y: 0, width: 375, height: 600)

    func testTheRestartOfContactPaymentsCanBeReadInFullOnTheSmallestPhone() async throws {
        for language in ["en", "de", "pl", "fr", "pt", "es"] {
            for size in [DynamicTypeSize.large, .xxxLarge, .accessibility5] {
                try await assertThatAllCanBeRead(Self.restart, language, size)
            }
        }
    }

    func testAForceTransferCanBeReadInFullOnTheSmallestPhone() async throws {
        for size in [DynamicTypeSize.large, .xxxLarge, .accessibility5] {
            try await assertThatAllCanBeRead(Self.forceTransfer, "de", size)
        }
    }

    func testAnotherDescriptionIsReadFromItsStart() async throws {
        let long = String(repeating: "All of this has to be read. ", count: 30)
        let host = host(sheet(description: "First. " + long), .xxxLarge)
        let window = show(host)
        defer { close(window) }
        let scroll = try XCTUnwrap(scrollView(in: window))
        scroll.contentOffset.y = scroll.contentSize.height - scroll.bounds.height
        window.layoutIfNeeded()

        host.rootView = AnyView(content(sheet(description: "Second. " + long), .xxxLarge))

        // The offset doesn't tell: the scroll view can be used again with the one from before.
        try await assert(window, shows: "second", scrolledTo: [nil], "Another description")
    }

    func testTheButtonsStayWhereTheyAreWhileWhatTheUserChoseRuns() throws {
        let texts = try texts(Self.forceTransfer, "de")
        func height(isContinuing: Bool) -> CGFloat {
            UIHostingController(rootView: content(sheet(texts, isContinuing: isContinuing), .large).fixedSize(horizontal: false, vertical: true))
                .sizeThatFits(in: Self.smallestSheet.size).height
        }
        XCTAssertEqual(height(isContinuing: true), height(isContinuing: false))
    }

    private typealias Texts = (nav: String, title: String, description: String, go: String, cancel: String)

    private func assertThatAllCanBeRead(_ keys: Texts, _ language: String, _ size: DynamicTypeSize) async throws {
        let texts = try texts(keys, language)
        let window = show(host(sheet(texts), size))
        defer { close(window) }
        let (description, name) = (letters(texts.description), "\(texts.nav), \(size)")

        let scroll = scrollView(in: window)
        let end = scroll.map { max(0, $0.contentSize.height - $0.bounds.height) } ?? 0
        if let scroll {
            // As much as the space that goes with the image, where that is too little for one.
            XCTAssertLessThan(scroll.bounds.height - scroll.contentSize.height, 41, "\(name): the image can have that room")
        }
        // Beside buttons that stay in place, the description is seen from the start.
        if scroll.map({ $0.convert($0.bounds, to: window).maxY < window.bounds.maxY - 1 }) ?? true {
            try await assert(window, shows: String(description.prefix(12)), scrolledTo: [0], name)
            try await assert(window, shows: letters(texts.go), scrolledTo: [0], name)
            try await assert(window, shows: String(description.suffix(12)), scrolledTo: [end], "\(name), the end")
        } else {
            let steps = Array(stride(from: 0, to: end, by: 100))
            try await assert(window, shows: String(description.prefix(12)), scrolledTo: steps, name)
            try await assert(window, shows: String(description.suffix(12)), scrolledTo: steps.reversed(), "\(name), the end")
        }
        try await assert(window, shows: letters(texts.go), scrolledTo: [end], "\(name), the end")
    }

    /// Whether `expected` can be read with the sheet scrolled to one of `offsets`, nil being where it is.
    private func assert(
        _ window: UIWindow, shows expected: String, scrolledTo offsets: [CGFloat?], _ name: String, line: UInt = #line
    ) async throws {
        var shown = ""
        for offset in offsets {
            if let offset {
                scrollView(in: window)?.contentOffset.y = offset
            }
            for _ in 0 ..< 5 {
                shown = try letters(renderedText(window))
                guard !shown.contains(expected) else { return }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        XCTFail("\(name): no \(expected), at last \(shown)", line: line)
    }

    /// Plain letters alone, as recognized words can lose their accents, and lines are cut anywhere.
    private func letters(_ text: String) -> String {
        text.replacing(/<[^>]*>/, with: "").replacing("ł", with: "l")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isASCII && $0.isLetter }
    }

    private func texts(_ keys: Texts, _ language: String) throws -> Texts {
        let bundle = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)))
        func text(_ key: String) -> String {
            bundle.localizedString(forKey: key, value: nil, table: nil)
        }
        return (text(keys.nav), text(keys.title), text(keys.description), text(keys.go), text(keys.cancel))
    }

    private func sheet(_ texts: Texts, isContinuing: Bool = false) -> SheetIntro {
        SheetIntro(
            navTitle: texts.nav, title: texts.title, description: texts.description, image: "exclamation-mark", continueText: texts.go,
            cancelText: texts.cancel, isContinuing: isContinuing, onCancel: {}, onContinue: {}
        )
    }

    private func sheet(description: String) -> SheetIntro {
        sheet((nav: "Sheet", title: "Title", description: description, go: "Go", cancel: "Later"))
    }

    private func content(_ sheet: SheetIntro, _ size: DynamicTypeSize) -> some View {
        sheet.background(Color.black).dynamicTypeSize(size).preferredColorScheme(.dark)
    }

    private func host(_ sheet: SheetIntro, _ size: DynamicTypeSize) -> UIHostingController<AnyView> {
        let host = UIHostingController(rootView: AnyView(content(sheet, size)))
        host.safeAreaRegions = []
        return host
    }

    private func show(_ host: UIViewController) -> UIWindow {
        let window = UIWindow(frame: Self.smallestSheet)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        view as? UIScrollView ?? view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }
}
