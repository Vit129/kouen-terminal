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

        browser.createTab(url: URL(string: "about:blank")!)
        try await check(.phone, frame: 390, page: 390)
        try await check(.fit, frame: 930, page: 930)
    }
}
