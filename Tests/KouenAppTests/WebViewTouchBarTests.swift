import AppKit
import WebKit
import XCTest
@testable import KouenApp

/// Regression for the 4.29.0 crash on Touch Bar Macs: a selection change in a WKWebView made
/// WebKit build its text Touch Bar, and `WebCore::localizedString` dereferenced a null bundle
/// (EXC_BAD_ACCESS in `-[WKTextListTouchBarViewController initWithWebViewImpl:]`).
/// Every web view Kouen creates must opt out of the Touch Bar so that path never runs.
@MainActor
final class WebViewTouchBarTests: XCTestCase {
    private func webViews(in view: NSView) -> [WKWebView] {
        (view as? WKWebView).map { [$0] } ?? view.subviews.flatMap(webViews(in:))
    }

    /// A plain WKWebView returns nil here too while nothing is editable, so the check that
    /// fails without the fix is the override itself: WebKit only builds Touch Bars after its
    /// own `makeTouchBar` ran once, and the override must never call it.
    private func assertNoTouchBar(_ web: WKWebView, file: StaticString = #filePath, line: UInt = #line) {
        let selector = #selector(NSResponder.makeTouchBar)
        XCTAssertNotEqual(
            class_getMethodImplementation(type(of: web), selector),
            class_getMethodImplementation(WKWebView.self, selector),
            "\(type(of: web)) must override makeTouchBar", file: file, line: line)
        XCTAssertNil(web.makeTouchBar(), file: file, line: line)
    }

    func testBrowserPaneWebViewHasNoTouchBar() {
        let pane = BrowserPaneView(url: URL(string: "about:blank")!)
        assertNoTouchBar(pane.webView)
    }

    func testNewBrowserTabHasNoTouchBar() {
        let pane = BrowserPaneView(url: URL(string: "about:blank")!)
        let tab = pane.createTab(url: URL(string: "about:blank")!, skipLoad: true)
        assertNoTouchBar(tab)
    }

    func testPrewarmedWebViewHasNoTouchBar() throws {
        BrowserPaneRegistry.shared.prewarm()
        let warmed = try XCTUnwrap(BrowserPaneRegistry.shared.dequeueWarmedWebView())
        assertNoTouchBar(warmed)
    }

    func testMarkdownPreviewWebViewHasNoTouchBar() throws {
        let view = MarkdownPreviewView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.load(markdown: "# Title", fileURL: nil)
        let web = try XCTUnwrap(webViews(in: view).first)
        assertNoTouchBar(web)
    }
}
