import AppKit
import WebKit
import XCTest
@testable import KouenApp

@MainActor
final class BrowserRetryAndReloadTests: XCTestCase {
    private final class RecordingWebView: WKWebView {
        var mockURL: URL?
        override var url: URL? { mockURL }
        var mockIsLoading = false
        override var isLoading: Bool { mockIsLoading }
        var loadCalls: [URLRequest] = []
        var loadFileURLCalls: [(url: URL, readAccess: URL)] = []
        var reloadCalls = 0
        var originReloadCalls = 0
        var returnNonNilReloadNavigation = true

        override func load(_ request: URLRequest) -> WKNavigation? {
            loadCalls.append(request)
            return nil
        }

        override func loadFileURL(_ URL: URL, allowingReadAccessTo readAccessURL: URL) -> WKNavigation? {
            loadFileURLCalls.append((URL, readAccessURL))
            return nil
        }

        override func reload() -> WKNavigation? {
            reloadCalls += 1
            // Simulate real WKWebView returning a non-nil navigation even when url is nil.
            if returnNonNilReloadNavigation {
                return super.load(URLRequest(url: URL(string: "about:blank")!))
            }
            return nil
        }

        override func reloadFromOrigin() -> WKNavigation? {
            originReloadCalls += 1
            return nil
        }
    }

    private func key(_ chars: String, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: chars,
            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 15
        )!
    }

    func testAttemptRetryReloadsRequestedURLWhenNoPageCommitted() {
        let targetURL = URL(string: "http://127.0.0.1:49199/app")!
        let web = RecordingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.mockURL = nil // Initial load failed before commit.
        let pane = BrowserPaneView(url: targetURL, paneID: UUID(), webView: web)
        defer { pane.prepareForDisposal() }

        web.loadCalls.removeAll()
        pane.webView(web, didFailProvisionalNavigation: nil, withError: URLError(.cannotConnectToHost))
        pane.attemptRetry()

        XCTAssertEqual(web.reloadCalls, 0, "Must not rely on reload() when webView.url is nil (real WKWebView returns non-nil and does nothing)")
        XCTAssertEqual(web.loadCalls.map(\.url), [targetURL], "Retry after failed first load must load the remembered requested URL again")
    }

    func testReloadButtonAndCmdRReloadRequestedURLWhenNoPageCommitted() {
        let targetURL = URL(string: "http://127.0.0.1:49199/dashboard")!
        let web = RecordingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.mockURL = nil
        let pane = BrowserPaneView(url: targetURL, paneID: UUID(), webView: web)
        defer { pane.prepareForDisposal() }

        web.loadCalls.removeAll()
        pane.reloadStopButton.performClick(nil)
        XCTAssertEqual(web.reloadCalls, 0, "Reload button must not call reload() when no page has committed")
        XCTAssertEqual(web.loadCalls.map(\.url), [targetURL])

        web.loadCalls.removeAll()
        XCTAssertTrue(pane.performKeyEquivalent(with: key("r", [.command])))
        XCTAssertEqual(web.reloadCalls, 0)
        XCTAssertEqual(web.loadCalls.map(\.url), [targetURL])

        web.loadCalls.removeAll()
        XCTAssertTrue(pane.performKeyEquivalent(with: key("R", [.command, .shift])))
        XCTAssertEqual(web.originReloadCalls, 0)
        XCTAssertEqual(web.loadCalls.map(\.url), [targetURL])
    }

    func testCommittedPageStillUsesReloadAndReloadFromOrigin() {
        let targetURL = URL(string: "https://example.com")!
        let web = RecordingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.mockURL = targetURL
        web.returnNonNilReloadNavigation = false
        let pane = BrowserPaneView(url: targetURL, paneID: UUID(), webView: web)
        defer { pane.prepareForDisposal() }

        web.loadCalls.removeAll()
        pane.reloadStopButton.performClick(nil)
        XCTAssertEqual(web.reloadCalls, 1)
        XCTAssertTrue(web.loadCalls.isEmpty)

        XCTAssertTrue(pane.performKeyEquivalent(with: key("R", [.command, .shift])))
        XCTAssertEqual(web.originReloadCalls, 1)
        XCTAssertTrue(web.loadCalls.isEmpty)
    }

    func testReloadButtonReusesLoadFileURLWhenLocalFileNotYetCommitted() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-retry-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let page = dir.appendingPathComponent("index.html")
        try "<body>hi</body>".write(to: page, atomically: true, encoding: .utf8)
        let resolvedPage = page.standardizedFileURL.resolvingSymlinksInPath()

        let web = RecordingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.mockURL = nil
        let pane = BrowserPaneView(url: page, paneID: UUID(), webView: web, allowLocalFile: true)
        defer { pane.prepareForDisposal() }

        web.loadFileURLCalls.removeAll()
        pane.reloadStopButton.performClick(nil)
        XCTAssertEqual(web.reloadCalls, 0)
        XCTAssertEqual(web.loadFileURLCalls.count, 1)
        XCTAssertEqual(web.loadFileURLCalls.first?.url, resolvedPage)
    }
}
