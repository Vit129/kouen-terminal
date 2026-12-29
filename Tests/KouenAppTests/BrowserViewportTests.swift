import AppKit
import XCTest
@testable import KouenApp

@MainActor
final class BrowserViewportTests: XCTestCase {
    func testNarrowScreensAreCentredAndWideOnesScaled() {
        XCTAssertEqual(BrowserViewport.fit.placement(in: 900).margin, 0)
        XCTAssertEqual(BrowserViewport.fit.placement(in: 900).scale, 1)
        XCTAssertEqual(BrowserViewport.phone.placement(in: 900).margin, 235)
        XCTAssertEqual(BrowserViewport.phone.placement(in: 466, isLandscape: true).scale, 0.5)
        XCTAssertEqual(BrowserViewport.laptop.placement(in: 756).scale, 0.5)
        XCTAssertEqual(BrowserViewport.laptop.placement(in: 756, isLandscape: true).scale, 0.5, "a laptop does not turn")
        XCTAssertEqual(BrowserViewport.laptop.placement(in: 0).scale, 1)
        for viewport in BrowserViewport.allCases {
            for isLandscape in [false, true] {
                XCTAssertNotNil(NSImage(systemSymbolName: viewport.symbol(isLandscape: isLandscape), accessibilityDescription: nil))
            }
        }
    }

    /// Reads what the page itself sees, in the real pane, as narrow as the side panel is.
    func testThePageIsLaidOutForTheDeviceWithTextInProportion() async throws {
        let browser = BrowserPaneView(url: URL(string: "about:blank")!)
        // In a window: alone, the pane would grow to the address field's preferred width.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 543, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = browser
        defer { window.close() }
        browser.frame = NSRect(x: 0, y: 0, width: 543, height: 600)
        XCTAssertTrue(browser.viewportButton.isHidden, "a pane in the tree keeps its toolbar")
        browser.showAsSection(isInPanel: true)
        XCTAssertFalse(browser.viewportButton.isHidden)
        // Two tabs bring the list on the left, which leaves the page less room than a phone needs.
        browser.createTab(url: URL(string: "about:blank")!, skipLoad: true)
        browser.selectTab(at: 0)
        browser.layoutSubtreeIfNeeded()
        let (room, height) = (browser.webView.frame.width, browser.webView.frame.height)
        XCTAssertLessThan(room, 430)

        let text = "document.body.innerHTML = '<span id=t style=\"font:12px Helvetica\">Cost $8,608</span>'; document.getElementById('t').offsetWidth"
        let textWidth = try await browser.webView.evaluateJavaScript(text) as? Double

        func check(_ viewport: BrowserViewport, isLandscape: Bool = false, page: Double) async throws {
            browser.viewportController.select(viewport, isLandscape: isLandscape)
            browser.layoutSubtreeIfNeeded()
            XCTAssertEqual(browser.webView.frame.width, room, accuracy: 1, "\(viewport)")
            XCTAssertEqual(browser.webView.frame.height, height, accuracy: 1, "no empty bars: \(viewport)")
            var seen = 0.0
            for _ in 0..<100 {
                seen = try await browser.webView.evaluateJavaScript("window.innerWidth") as? Double ?? 0
                if abs(seen - page) <= 2 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(seen, page, accuracy: 2, "\(viewport)")
            let now = try await browser.webView.evaluateJavaScript(text) as? Double
            XCTAssertEqual(try XCTUnwrap(now), try XCTUnwrap(textWidth), accuracy: 1, "text grows out of its layout: \(viewport)")
        }
        try await check(.phone, page: 430)
        try await check(.tablet, page: 744)
        try await check(.tablet, isLandscape: true, page: 1133)
        try await check(.laptop, page: 1512)

        browser.createTab(url: URL(string: "about:blank")!)
        try await check(.laptop, page: 1512)
        try await check(.phone, isLandscape: true, page: 932)
        try await check(.fit, page: room)
        browser.selectTab(at: 0)
        try await check(.fit, page: room)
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
