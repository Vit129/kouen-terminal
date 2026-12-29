import AppKit
import XCTest
@testable import KouenApp

@MainActor
final class BrowserViewportTests: XCTestCase {
    func testNarrowScreensAreCentredAndWideOnesScaled() {
        func place(_ viewport: BrowserViewport, _ room: CGFloat, isLandscape: Bool = false) -> BrowserViewportPlacement {
            BrowserViewportPlacement(screen: viewport.screen(isLandscape: isLandscape), room: room)
        }
        XCTAssertEqual(place(.fit, 900), BrowserViewportPlacement(screen: nil, room: 900))
        XCTAssertNil(place(.fit, 900).height)
        XCTAssertEqual(place(.phone, 900).margin, 235)
        XCTAssertEqual(place(.phone, 900).height, 932)
        XCTAssertEqual(place(.phone, 466, isLandscape: true).zoom, 0.5)
        XCTAssertEqual(place(.phone, 466, isLandscape: true).height, 215)
        XCTAssertEqual(place(.laptop, 756).zoom, 0.5)
        XCTAssertEqual(place(.laptop, 756).height, 491)
        XCTAssertEqual(place(.laptop, 756, isLandscape: true), place(.laptop, 756), "a laptop does not turn")
        XCTAssertEqual(place(.laptop, 0).zoom, 1)
        for viewport in BrowserViewport.allCases {
            for isLandscape in [false, true] {
                XCTAssertNotNil(NSImage(systemSymbolName: viewport.symbol(isLandscape: isLandscape), accessibilityDescription: nil))
            }
        }
    }

    /// Reads the width the page itself sees, in the real pane.
    func testThePageSeesTheChosenScreenAlsoInAnotherTab() async throws {
        let browser = BrowserPaneView(url: URL(string: "about:blank")!)
        browser.frame = NSRect(x: 0, y: 0, width: 1150, height: 600)
        XCTAssertTrue(browser.viewportButton.isHidden, "the old layout keeps its toolbar")
        browser.showAsSection(isInPanel: true)
        XCTAssertFalse(browser.viewportButton.isHidden)

        func check(_ viewport: BrowserViewport, isLandscape: Bool = false, frame: CGFloat, page: Double) async throws {
            browser.viewportController.select(viewport, isLandscape: isLandscape)
            browser.layoutSubtreeIfNeeded()
            XCTAssertEqual(browser.webView.frame.width, frame, accuracy: 1, "\(viewport)")
            var seen = 0.0
            for _ in 0..<100 {
                seen = try await browser.webView.evaluateJavaScript("window.innerWidth") as? Double ?? 0
                if abs(seen - page) <= 2 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(seen, page, accuracy: 2, "\(viewport)")
        }
        try await check(.phone, frame: 430, page: 430)
        XCTAssertLessThanOrEqual(browser.webView.frame.height, 600, "a low panel cuts the page, it does not grow")
        try await check(.tablet, frame: 744, page: 744)
        try await check(.laptop, frame: 930, page: 1512)
        try await check(.phone, isLandscape: true, frame: 930, page: 932)
        XCTAssertEqual(browser.webView.frame.height, 429, accuracy: 1)
        let isLandscape = try await browser.webView.evaluateJavaScript("matchMedia('(orientation: landscape)').matches") as? Bool
        XCTAssertEqual(isLandscape, true)

        browser.createTab(url: URL(string: "about:blank")!)
        try await check(.phone, isLandscape: true, frame: 930, page: 932)
        let stack = try XCTUnwrap(browser.webView.superview as? NSStackView)
        let row = try XCTUnwrap(stack.arrangedSubviews.firstIndex(of: browser.webView))
        let (above, below) = (stack.arrangedSubviews[row - 1].frame.height, stack.arrangedSubviews[row + 1].frame.height)
        XCTAssertEqual(above, below, accuracy: 1, "the page stands in the middle")
        XCTAssertGreaterThan(above, 20)
        try await check(.fit, frame: 930, page: 930)
        XCTAssertGreaterThan(browser.webView.frame.height, 450, "the page fills the panel again")
    }

    /// In a window the change goes through a still of the page, which must always leave again.
    func testSwitchingInAWindowEndsOnTheLastChoiceWithNothingLeftOver() async throws {
        let browser = BrowserPaneView(url: URL(string: "about:blank")!)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1150, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = browser
        browser.frame = NSRect(x: 0, y: 0, width: 1150, height: 600)
        browser.showAsSection(isInPanel: true)
        browser.viewportController.select(.phone)
        browser.viewportController.select(.laptop)
        browser.viewportController.select(.tablet)
        func covers() -> Int { browser.subviews.filter { $0 is PageTransitionCover }.count }
        var sawCover = false
        for _ in 0..<150 {
            try await Task.sleep(for: .milliseconds(20))
            sawCover = sawCover || covers() > 0
            if sawCover, covers() == 0 { break }
        }
        browser.layoutSubtreeIfNeeded()
        XCTAssertTrue(sawCover)
        XCTAssertEqual(covers(), 0)
        XCTAssertEqual(browser.webView.frame.width, 744, accuracy: 1)
        window.close()
    }
}
