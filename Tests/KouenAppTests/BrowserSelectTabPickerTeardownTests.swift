import AppKit
import WebKit
import XCTest
@testable import KouenApp

@MainActor
final class BrowserSelectTabPickerTeardownTests: XCTestCase {
    private final class RecordingWebView: WKWebView {
        var evaluateJavaScriptCalls: [String] = []
        override func evaluateJavaScript(
            _ javaScriptString: String,
            completionHandler: (@MainActor @Sendable (Any?, (any Error)?) -> Void)? = nil
        ) {
            evaluateJavaScriptCalls.append(javaScriptString)
            completionHandler?(nil, nil)
        }
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    func testSelectTabTearsDownElementPickerOnOldWebViewBeforeSwap() {
        let tab0Web = RecordingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let pane = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID(), webView: tab0Web)
        defer { pane.prepareForDisposal() }

        let tab1Web = pane.createTab(url: URL(string: "about:blank")!, skipLoad: true)
        pane.selectTab(at: 0)

        // Activate element picker on tab 0.
        pane.designModeButton.performClick(nil)
        XCTAssertEqual(pane.designModeButton.contentTintColor, KouenDesign.chrome.accent)

        // Drain async enable task, then record calls during tab swap.
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        tab0Web.evaluateJavaScriptCalls.removeAll()
        var tab1Calls: [String] = []

        // Switch to tab 1.
        pane.selectTab(at: 1)
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))

        XCTAssertTrue(
            tab0Web.evaluateJavaScriptCalls.contains { $0.contains("__kouenSetElementPickerEnabled(false, true)") },
            "selectTab must disable the element picker on the old tab's web view before swapping"
        )
        XCTAssertEqual(
            pane.designModeButton.contentTintColor,
            KouenDesign.chrome.textSecondary,
            "selectTab must reset the element picker toolbar button tint"
        )
        tab1Calls = (tab1Web as? RecordingWebView)?.evaluateJavaScriptCalls ?? []
        XCTAssertFalse(
            tab1Calls.contains { $0.contains("__kouenSetElementPickerEnabled(false, true)") },
            "Teardown JS must target the old web view, not the newly selected one"
        )
    }
}
