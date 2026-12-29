import AppKit
import XCTest
@testable import KouenApp

@MainActor
final class BrowserViewportTests: XCTestCase {
    func testNarrowScreensAreCentredAndWideOnesScaled() {
        XCTAssertEqual(BrowserViewport.fit.placement(in: 900).margin, 0)
        XCTAssertEqual(BrowserViewport.fit.placement(in: 900).zoom, 1)
        XCTAssertEqual(BrowserViewport.phone.placement(in: 900).margin, 255)
        XCTAssertEqual(BrowserViewport.phone.placement(in: 900).zoom, 1)
        XCTAssertEqual(BrowserViewport.desktop.placement(in: 640).margin, 0)
        XCTAssertEqual(BrowserViewport.desktop.placement(in: 640).zoom, 0.5)
        XCTAssertEqual(BrowserViewport.desktop.placement(in: 0).zoom, 1)
    }

    /// Reads the width the page itself sees, in the real pane.
    func testThePageSeesTheChosenScreenAlsoInAnotherTab() async throws {
        let browser = BrowserPaneView(url: URL(string: "about:blank")!)
        browser.frame = NSRect(x: 0, y: 0, width: 1150, height: 600)
        XCTAssertTrue(browser.viewportButton.isHidden, "the old layout keeps its toolbar")
        browser.showAsSection(isInPanel: true)
        XCTAssertFalse(browser.viewportButton.isHidden)

        func check(_ viewport: BrowserViewport, frame: CGFloat, page: Double) async throws {
            browser.viewportController.select(viewport)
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
        try await check(.phone, frame: 390, page: 390)
        try await check(.tablet, frame: 820, page: 820)
        try await check(.desktop, frame: 930, page: 1280)
        try await check(.phoneLandscape, frame: 844, page: 844)
        XCTAssertEqual(browser.webView.frame.height, 390, accuracy: 1)
        let isLandscape = try await browser.webView.evaluateJavaScript("matchMedia('(orientation: landscape)').matches") as? Bool
        XCTAssertEqual(isLandscape, true)
        try await check(.tabletLandscape, frame: 930, page: 1180)
        XCTAssertLessThanOrEqual(browser.webView.frame.height, 600, "a low panel cuts the page, it does not grow")

        browser.createTab(url: URL(string: "about:blank")!)
        try await check(.phone, frame: 390, page: 390)
        try await check(.phoneLandscape, frame: 844, page: 844)
        XCTAssertEqual(browser.webView.frame.height, 390, accuracy: 1)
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
        browser.viewportController.select(.desktop)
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
        XCTAssertEqual(browser.webView.frame.width, 820, accuracy: 1)
        window.close()
    }
}
