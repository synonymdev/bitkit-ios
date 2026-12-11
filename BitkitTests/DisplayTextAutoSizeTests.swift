@testable import Bitkit
import SwiftUI
import XCTest

final class DisplayTextAutoSizeTests: XCTestCase {
    func testResolveTargetMaxLinesTargetsExplicitNewlineCountWhenPreserved() {
        XCTAssertNil(DisplayAutoSize.resolveTargetMaxLines(for: "ADD YOUR HARDWARE WALLET", maxLines: nil))
        XCTAssertEqual(DisplayAutoSize.resolveTargetMaxLines(for: "SATOSHI NAKAMOTO", maxLines: 2), 2)
        XCTAssertEqual(DisplayAutoSize.resolveTargetMaxLines(for: "FOUND\nPROFILE & CONTACTS", maxLines: nil), 2)
        XCTAssertEqual(DisplayAutoSize.resolveTargetMaxLines(for: "LINE 1\nLINE 2\nLINE 3", maxLines: 2), 2)
        XCTAssertNil(
            DisplayAutoSize.resolveTargetMaxLines(
                for: "SEND\nBITCOIN\nTO YOUR\nSPENDING BALANCE",
                maxLines: nil,
                preserveLineBreaks: false
            )
        )
    }

    func testHasMidWordWrapDetectsSplitsAndAllowsUnicodeLineBreakBoundaries() {
        let usLocale = Locale(identifier: "en_US")
        let zhLocale = Locale(identifier: "zh_CN")
        let jaLocale = Locale(identifier: "ja_JP")
        let deLocale = Locale(identifier: "de_DE")
        let ruLocale = Locale(identifier: "ru_RU")

        XCTAssertFalse(DisplayAutoSize.hasMidWordWrap(in: "FOUND\nPROFILE", lineStarts: [0, 6], locale: usLocale))
        XCTAssertFalse(DisplayAutoSize.hasMidWordWrap(in: "ADD YOUR HARDWARE", lineStarts: [0, 9], locale: usLocale))
        XCTAssertFalse(DisplayAutoSize.hasMidWordWrap(in: "BITCOIN-WALLET", lineStarts: [0, 8], locale: usLocale))
        XCTAssertFalse(DisplayAutoSize.hasMidWordWrap(in: "BTC/USD", lineStarts: [0, 4], locale: usLocale))
        XCTAssertFalse(DisplayAutoSize.hasMidWordWrap(in: "中文个人资料名称", lineStarts: [0, 4], locale: zhLocale))
        XCTAssertFalse(DisplayAutoSize.hasMidWordWrap(in: "山田太郎プロフィール", lineStarts: [0, 4], locale: jaLocale))
        XCTAssertFalse(DisplayAutoSize.hasMidWordWrap(in: "あいうえおかきく", lineStarts: [0, 4], locale: jaLocale))
        XCTAssertFalse(DisplayAutoSize.hasMidWordWrap(in: "SHORT", lineStarts: [0], locale: usLocale))
        XCTAssertTrue(DisplayAutoSize.hasMidWordWrap(in: "WIEDERHERSTELLUNG", lineStarts: [0, 14], locale: deLocale))
        XCTAssertTrue(DisplayAutoSize.hasMidWordWrap(in: "ВОССТАНОВЛЕНИЕ", lineStarts: [0, 7], locale: ruLocale))
    }

    func testFindFontSizeReturnsMaxOnFirstCheckWhenFitting() {
        var calls = 0
        let resolved = DisplayAutoSize.findFontSize(minValue: 20, maxValue: 44, stepValue: 1) { _ in
            calls += 1
            return true
        }

        XCTAssertEqual(resolved, 44)
        XCTAssertEqual(calls, 1)
    }

    func testFindFontSizePicksLargestFittingStepWithoutRecheckingMax() {
        var checked: [CGFloat] = []
        let resolved = DisplayAutoSize.findFontSize(minValue: 20, maxValue: 44, stepValue: 1) { size in
            checked.append(size)
            return size <= 33
        }

        XCTAssertEqual(resolved, 33)
        XCTAssertEqual(checked.filter { $0 == 44 }.count, 1)
    }

    func testFindFontSizeClampsToMinAndHandlesDegenerateBounds() {
        XCTAssertEqual(DisplayAutoSize.findFontSize(minValue: 20, maxValue: 44, stepValue: 1) { _ in false }, 20)
        XCTAssertEqual(DisplayAutoSize.findFontSize(minValue: 20, maxValue: 16, stepValue: 1) { _ in false }, 16)
        XCTAssertEqual(DisplayAutoSize.findFontSize(minValue: 20, maxValue: 44, stepValue: 0) { _ in false }, 44)
    }

    func testShortDisplayTitleKeepsFullSize() {
        let resolved = DisplayAutoSize.resolveFontSize(
            for: "Coming\n<accent>soon</accent>",
            availableWidth: 328,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertEqual(resolved, 44)
    }

    func testExplicitNewlineTitleShrinksOnNarrowWidth() {
        let resolved = DisplayAutoSize.resolveFontSize(
            for: "Found\n<accent>profile & contacts</accent>",
            availableWidth: 240,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertLessThan(resolved, 44)
        XCTAssertGreaterThanOrEqual(resolved, DisplayAutoSize.minFontSize)
    }

    func testTitleWithoutNewlinesKeepsFullSizeWhenWrappingAtWordBoundaries() {
        let resolved = DisplayAutoSize.resolveFontSize(
            for: "Add your <accent>hardware wallet</accent>",
            availableWidth: 328,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertEqual(resolved, 44)
    }

    func testLongSingleWordWithoutNewlinesShrinksToAvoidMidWordWrap() {
        let resolved = DisplayAutoSize.resolveFontSize(
            for: "Wiederherstellung fehlgeschlagen",
            availableWidth: 260,
            locale: Locale(identifier: "de_DE")
        )

        XCTAssertLessThan(resolved, 44)
        XCTAssertGreaterThanOrEqual(resolved, DisplayAutoSize.minFontSize)
    }

    func testCjkProfileNameKeepsFullSizeWhenWrappingAcrossAllowedLines() {
        let resolved = DisplayAutoSize.resolveFontSize(
            for: "山田太郎比特币资料",
            availableWidth: 240,
            maxLines: 2,
            locale: Locale(identifier: "zh_CN")
        )

        XCTAssertEqual(resolved, 44)
    }

    func testEmptyStateSpendingTitleWrapsAtFullSizeWhenPreserveLineBreaksIsFalse() {
        let resolved = DisplayAutoSize.resolveFontSize(
            for: "<accent>Send\nbitcoin</accent>\nto your\nspending balance",
            availableWidth: 240,
            preserveLineBreaks: false,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertEqual(resolved, 44)
    }

    func testEmptyStateLongSingleWordStillShrinksWhenPreserveLineBreaksIsFalse() {
        let resolved = DisplayAutoSize.resolveFontSize(
            for: "<accent>Stuur\nbitcoin</accent>\nnaar uw\nbestedingssaldo",
            availableWidth: 240,
            preserveLineBreaks: false,
            locale: Locale(identifier: "nl_NL")
        )

        XCTAssertLessThan(resolved, 44)
        XCTAssertGreaterThanOrEqual(resolved, DisplayAutoSize.minFontSize)
    }

    func testLargeDynamicTypeShrinksToPreserveExplicitNewlines() {
        let normal = DisplayAutoSize.resolveFontSize(
            for: "About your\n<accent>spending balance</accent>",
            availableWidth: 328,
            dynamicTypeSize: .large,
            locale: Locale(identifier: "en_US")
        )
        let large = DisplayAutoSize.resolveFontSize(
            for: "About your\n<accent>spending balance</accent>",
            availableWidth: 328,
            dynamicTypeSize: .xxLarge,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertLessThan(large, normal)
        XCTAssertGreaterThanOrEqual(large, DisplayAutoSize.minFontSize)
    }

    func testExtremelyLongLineClampsAtMinFontSize() {
        let resolved = DisplayAutoSize.resolveFontSize(
            for: "A very long display line that cannot possibly fit on one line\nsecond",
            availableWidth: 160,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertEqual(resolved, DisplayAutoSize.minFontSize)
    }
}
