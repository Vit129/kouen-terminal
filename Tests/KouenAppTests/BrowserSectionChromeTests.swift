import AppKit
import XCTest
@testable import KouenApp

@MainActor
final class BrowserSectionChromeTests: XCTestCase {
    private func makeChrome(width: CGFloat = 1150) -> (pane: NSView, page: NSView, chrome: BrowserSectionChrome) {
        let pane = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 600))
        let page = NSView()
        page.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(page)
        let chrome = BrowserSectionChrome(in: pane, content: page, select: { _ in }, close: { _ in }, newTab: {})
        page.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
        page.bottomAnchor.constraint(equalTo: pane.bottomAnchor).isActive = true
        return (pane, page, chrome)
    }

    private func makeItems(_ count: Int) -> [BrowserTabItem] {
        (0..<count).map { BrowserTabItem(id: UUID(), title: "Tab \($0 + 1)", url: URL(string: "https://example.com/\($0 + 1)")) }
    }

    func testDraggingTheEdgeSetsHowWideThePageIs() {
        let (pane, page, chrome) = makeChrome(width: 1150)
        chrome.model.items = makeItems(2)
        func pageWidth() -> CGFloat {
            pane.layoutSubtreeIfNeeded()
            return page.frame.width
        }
        XCTAssertTrue(chrome.divider.isHidden, "a pane in the tree has no list to resize")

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

    func testSingleTabUsesTopRowAndSwitchesCleanlyWithSecondTabAndFullSize() {
        let (pane, page, chrome) = makeChrome(width: 1150)
        var reportedWidths: [CGFloat] = []
        chrome.onPageWidth = { reportedWidths.append($0) }
        func pageWidth() -> CGFloat {
            pane.layoutSubtreeIfNeeded()
            return page.frame.width
        }

        // Old layout never shows the left list, even with two tabs.
        chrome.model.items = makeItems(2)
        chrome.updateList(paneWidth: 1150)
        XCTAssertFalse(chrome.isListShown)
        XCTAssertTrue(chrome.divider.isHidden)
        XCTAssertEqual(pageWidth(), 1150)

        // One tab in the Browser section keeps the top row and gives full width.
        reportedWidths.removeAll()
        chrome.model.items = makeItems(1)
        chrome.show(paneWidth: 1150)
        XCTAssertFalse(chrome.isListShown)
        XCTAssertTrue(chrome.divider.isHidden)
        XCTAssertEqual(pageWidth(), 1150)
        XCTAssertEqual(reportedWidths.last, 1150)

        // Opening a second tab shows the left list and reports the narrower page width.
        chrome.model.items = makeItems(2)
        chrome.updateList(paneWidth: 1150)
        XCTAssertTrue(chrome.isListShown)
        XCTAssertFalse(chrome.divider.isHidden)
        XCTAssertEqual(pageWidth(), 930)
        XCTAssertEqual(reportedWidths.last, 930)

        // Dragging and closing back to one tab keeps the dragged width for later.
        chrome.resizeList(to: 382)
        XCTAssertEqual(pageWidth(), 768)
        XCTAssertEqual(reportedWidths.last, 768)
        chrome.model.items = makeItems(1)
        chrome.updateList(paneWidth: 1150)
        XCTAssertFalse(chrome.isListShown)
        XCTAssertTrue(chrome.divider.isHidden)
        XCTAssertEqual(pageWidth(), 1150)
        XCTAssertEqual(reportedWidths.last, 1150)

        // Reopening a second tab restores the dragged width.
        chrome.model.items = makeItems(2)
        chrome.updateList(paneWidth: 1150)
        XCTAssertTrue(chrome.isListShown)
        XCTAssertEqual(pageWidth(), 768)
        XCTAssertEqual(reportedWidths.last, 768)

        // Full size hides the list regardless of tab count.
        chrome.isFullSize = true
        XCTAssertFalse(chrome.isListShown)
        XCTAssertEqual(pageWidth(), 1150)
        XCTAssertEqual(reportedWidths.last, 1150)
        chrome.model.items = makeItems(1)
        chrome.updateList(paneWidth: 1150)
        XCTAssertFalse(chrome.isListShown)
        XCTAssertEqual(reportedWidths.last, 1150)
    }
}
