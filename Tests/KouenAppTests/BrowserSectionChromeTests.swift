import AppKit
import XCTest
@testable import KouenApp

@MainActor
final class BrowserSectionChromeTests: XCTestCase {
    func testDraggingTheEdgeSetsHowWideThePageIs() {
        let pane = NSView(frame: NSRect(x: 0, y: 0, width: 1150, height: 600))
        let page = NSView()
        page.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(page)
        let chrome = BrowserSectionChrome(in: pane, content: page, select: { _ in }, close: { _ in }, newTab: {})
        page.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
        page.bottomAnchor.constraint(equalTo: pane.bottomAnchor).isActive = true
        func pageWidth() -> CGFloat {
            pane.layoutSubtreeIfNeeded()
            return page.frame.width
        }
        XCTAssertTrue(chrome.divider.isHidden, "the old layout has no list to resize")

        chrome.show(paneWidth: 1150)
        XCTAssertFalse(chrome.divider.isHidden)
        XCTAssertEqual(pageWidth(), 930)
        chrome.resizeList(to: 382)
        XCTAssertEqual(pageWidth(), 768)
        XCTAssertEqual(chrome.divider.frame.midX, 382, accuracy: 0.5)
        XCTAssertTrue(pane.hitTest(NSPoint(x: 383, y: 300)) === chrome.divider, "the page must not cover the edge")

        chrome.resizeList(to: 1100)
        XCTAssertEqual(pageWidth(), 320)
        chrome.resizeList(to: nil)
        XCTAssertEqual(pageWidth(), 930)

        chrome.resizeList(to: 382)
        chrome.isFullSize = true
        XCTAssertEqual(pageWidth(), 1150, "at full size the tabs are above the page")
        XCTAssertTrue(chrome.divider.isHidden)
        chrome.updateList(paneWidth: 1150)
        XCTAssertFalse(chrome.isListShown, "a resize does not bring the list back")
        chrome.isFullSize = false
        XCTAssertEqual(pageWidth(), 768, "the list comes back as wide as the user left it")
    }
}
