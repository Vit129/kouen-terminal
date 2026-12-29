import AppKit
import KouenCore
import KouenIPC
import WebKit
import XCTest
@testable import KouenApp

@MainActor
final class BrowserLocalHTMLSecurityTests: XCTestCase {
    private final class MockNavAction: WKNavigationAction {
        private let mockRequest: URLRequest
        private let mockType: WKNavigationType
        private let mockTargetFrame: WKFrameInfo?

        init(url: URL, type: WKNavigationType = .other, targetFrame: WKFrameInfo? = nil) {
            self.mockRequest = URLRequest(url: url)
            self.mockType = type
            self.mockTargetFrame = targetFrame
            super.init()
        }

        override var request: URLRequest { mockRequest }
        override var navigationType: WKNavigationType { mockType }
        override var targetFrame: WKFrameInfo? { mockTargetFrame }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-local-html-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testUserOpenedLocalHTMLViaOpenBrowserPaneLoadsAndReloads() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let page = dir.appendingPathComponent("live.html")
        let js = dir.appendingPathComponent("app.js")
        try "<body>V1<script src=\"app.js\"></script></body>".write(to: page, atomically: true, encoding: .utf8)
        try "document.body.append('-JS1')".write(to: js, atomically: true, encoding: .utf8)

        let coord = SessionCoordinator.shared
        let prevSnapshot = coord.snapshot
        let prevSurfaceIndex = coord.surfaceIndex
        let prevActiveSurfaceID = coord.activeSurfaceID
        let prevSuppress = coord.suppressActivePaneSync
        let browserID = UUID()
        defer {
            coord.splitPaneCoordinator.closeBrowserPane(paneID: browserID)
            BrowserPaneRegistry.shared.get(browserID)?.prepareForDisposal()
            BrowserPaneRegistry.shared.unregister(browserID)
            coord.suppressActivePaneSync = prevSuppress
            coord.daemonSyncService.applyLocalSnapshot(prevSnapshot)
            coord.surfaceIndex = prevSurfaceIndex
            coord.activeSurfaceID = prevActiveSurfaceID
        }

        // Open on a background tab so openBrowserPane creates and registers BrowserPaneView directly.
        let tabA = Tab(id: TabID(), cwd: dir.path, rootPane: .leaf(PaneLeaf()))
        let tabB = Tab(id: TabID(), cwd: dir.path, rootPane: .leaf(PaneLeaf()))
        let sesA = SessionGroup(id: SessionID(), tabs: [tabA], activeTabID: tabA.id)
        let sesB = SessionGroup(id: SessionID(), tabs: [tabB], activeTabID: tabB.id)
        let ws = Workspace(id: WorkspaceID(), name: "W", sessions: [sesA, sesB], activeSessionID: sesB.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)
        coord.suppressActivePaneSync = true
        coord.daemonSyncService.applyLocalSnapshot(snap)
        coord.surfaceIndex = coord.daemonSyncService.buildSurfaceIndex(snap)
        coord.suppressActivePaneSync = false

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil }

        // User action (no originSurfaceID): currently active tab B opens local .html file.
        let opened = coord.splitPaneCoordinator.openBrowserPane(url: page, direction: .horizontal, paneID: browserID)
        XCTAssertEqual(opened, browserID)
        // Build via BrowserIntegrationController just like PaneContainerView does.
        let bic = BrowserIntegrationController()
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = host
        bic.buildNode(BrowserLeaf(id: browserID, url: page), into: host)
        let pane = try XCTUnwrap(BrowserPaneRegistry.shared.get(browserID))

        XCTAssertTrue(pane.errorBanner.isHidden, "User-opened local .html must not show blocked error banner: \(pane.errorLabel.stringValue)")
        try await pane.waitForLoad(timeout: 5)
        let firstText = try await pane.evaluateJS("document.body.innerText")
        XCTAssertEqual(firstText, "V1-JS1")
        XCTAssertFalse(pane.viewSourceButton.isHidden, "View Source button must show for local .html file")

        try "<body>V2<script src=\"app.js\"></script></body>".write(to: page, atomically: true, encoding: .utf8)
        try "document.body.append('-JS2')".write(to: js, atomically: true, encoding: .utf8)
        pane.reloadStopButton.performClick(nil)
        try await pane.waitForLoad(timeout: 5)
        let secondText = try await pane.evaluateJS("document.body.innerText")
        XCTAssertEqual(secondText, "V2-JS2")
    }

    func testBlockedRoutesCannotReachLocalHTMLFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pageA = dir.appendingPathComponent("a.html")
        let pageB = dir.appendingPathComponent("b.html")
        let missing = dir.appendingPathComponent("missing.html")
        let txt = dir.appendingPathComponent("secret.txt")
        let symlink = dir.appendingPathComponent("evil.html")
        let fakeDir = dir.appendingPathComponent("folder.html")
        try "<body>A</body>".write(to: pageA, atomically: true, encoding: .utf8)
        try "<body>B</body>".write(to: pageB, atomically: true, encoding: .utf8)
        try "secret".write(to: txt, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: txt)
        try FileManager.default.createDirectory(at: fakeDir, withIntermediateDirectories: true)

        let coord = SessionCoordinator.shared
        let prevSnapshot = coord.snapshot
        let prevSurfaceIndex = coord.surfaceIndex
        let prevActiveSurfaceID = coord.activeSurfaceID
        let prevSuppress = coord.suppressActivePaneSync
        let browserID = UUID()
        let surfA = SurfaceID()
        defer {
            coord.splitPaneCoordinator.closeBrowserPane(paneID: browserID)
            BrowserPaneRegistry.shared.get(browserID)?.prepareForDisposal()
            BrowserPaneRegistry.shared.unregister(browserID)
            coord.suppressActivePaneSync = prevSuppress
            coord.daemonSyncService.applyLocalSnapshot(prevSnapshot)
            coord.surfaceIndex = prevSurfaceIndex
            coord.activeSurfaceID = prevActiveSurfaceID
        }

        let leafA = PaneLeaf(id: UUID(), surfaceID: surfA, surfaces: [PaneSurface(id: surfA, title: "Shell")], activeSurfaceID: surfA)
        let tabA = Tab(id: TabID(), cwd: dir.path, rootPane: .leaf(leafA))
        let ses = SessionGroup(id: SessionID(), tabs: [tabA], activeTabID: tabA.id)
        let ws = Workspace(id: WorkspaceID(), name: "W", sessions: [ses], activeSessionID: ses.id)
        let snap = SessionSnapshot(workspaces: [ws], activeWorkspaceID: ws.id)
        coord.suppressActivePaneSync = true
        coord.daemonSyncService.applyLocalSnapshot(snap)
        coord.surfaceIndex = coord.daemonSyncService.buildSurfaceIndex(snap)
        coord.suppressActivePaneSync = false

        // 1. MCP kouenBrowserOpen validation rejects file:// even for existing .html
        XCTAssertNotNil(DaemonSyncService.browserOpenValidationError(for: pageA))

        // 2. openBrowserPane rejects agent origin, missing file, non-HTML, symlink to non-HTML, directory
        XCTAssertNil(coord.splitPaneCoordinator.openBrowserPane(url: pageA, direction: .horizontal, originSurfaceID: surfA))
        XCTAssertNil(coord.splitPaneCoordinator.openBrowserPane(url: missing, direction: .horizontal))
        XCTAssertNil(coord.splitPaneCoordinator.openBrowserPane(url: txt, direction: .horizontal))
        XCTAssertNil(coord.splitPaneCoordinator.openBrowserPane(url: symlink, direction: .horizontal))
        XCTAssertNil(coord.splitPaneCoordinator.openBrowserPane(url: fakeDir, direction: .horizontal))

        // 3. Direct navigate(to:), address bar, createTab, redirects, and links on a web tab cannot reach file://
        let pane = BrowserPaneView(url: URL(string: "about:blank")!, paneID: browserID)
        defer { pane.prepareForDisposal() }

        XCTAssertFalse(pane.navigate(to: pageA))
        XCTAssertFalse(pane.errorBanner.isHidden)

        pane.urlTextField.stringValue = pageA.absoluteString
        pane.urlTextField.sendAction(pane.urlTextField.action, to: pane.urlTextField.target)
        XCTAssertFalse(pane.errorBanner.isHidden)

        let beforeTabs = pane.tabCount
        _ = pane.createTab(url: pageA)
        XCTAssertEqual(pane.tabCount, beforeTabs)

        var webRedirectPolicy: WKNavigationActionPolicy?
        pane.webView(pane.webView, decidePolicyFor: MockNavAction(url: pageA, type: .other)) { webRedirectPolicy = $0 }
        XCTAssertEqual(webRedirectPolicy, .cancel)

        var webLinkPolicy: WKNavigationActionPolicy?
        pane.webView(pane.webView, decidePolicyFor: MockNavAction(url: pageA, type: .linkActivated)) { webLinkPolicy = $0 }
        XCTAssertEqual(webLinkPolicy, .cancel)

        // 4. Local page A may NOT link/redirect to sibling b.html, /etc/passwd, or itself via linkActivated
        let localPaneID = UUID()
        let localPane = BrowserPaneView(url: pageA, paneID: localPaneID, allowLocalFile: true)
        defer { localPane.prepareForDisposal() }
        let resolvedA = pageA.standardizedFileURL.resolvingSymlinksInPath()
        var siblingPolicy: WKNavigationActionPolicy?
        localPane.webView(localPane.webView, decidePolicyFor: MockNavAction(url: pageB, type: .other)) { siblingPolicy = $0 }
        XCTAssertEqual(siblingPolicy, .cancel)

        var passwdPolicy: WKNavigationActionPolicy?
        localPane.webView(localPane.webView, decidePolicyFor: MockNavAction(url: URL(fileURLWithPath: "/etc/passwd"), type: .other)) { passwdPolicy = $0 }
        XCTAssertEqual(passwdPolicy, .cancel)

        var localLinkPolicy: WKNavigationActionPolicy?
        localPane.webView(localPane.webView, decidePolicyFor: MockNavAction(url: resolvedA, type: .linkActivated)) { localLinkPolicy = $0 }
        XCTAssertEqual(localLinkPolicy, .cancel)

        // 5. Navigating away to https:// revokes local-file allowance so redirect back is blocked
        var remotePolicy: WKNavigationActionPolicy?
        localPane.webView(localPane.webView, decidePolicyFor: MockNavAction(url: URL(string: "https://example.com")!, type: .other)) { remotePolicy = $0 }
        XCTAssertEqual(remotePolicy, .allow)
        var redirectBackPolicy: WKNavigationActionPolicy?
        localPane.webView(localPane.webView, decidePolicyFor: MockNavAction(url: resolvedA, type: .other)) { redirectBackPolicy = $0 }
        XCTAssertEqual(redirectBackPolicy, .cancel)

        // 6. Subframe file:// is always cancelled
        XCTAssertEqual(BrowserPaneView.navigationActionPolicy(for: pageA, isMainFrame: false).policy, .cancel)
    }

    func testSectionLinksWorkInALocalPageButLinksToOtherFilesDoNot() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let page = dir.appendingPathComponent("report.html")
        let sibling = dir.appendingPathComponent("other.html")
        try """
        <body><a id="toc" href="#part">Part</a><a id="other" href="other.html">Other</a><h2 id="part">Part</h2></body>
        """.write(to: page, atomically: true, encoding: .utf8)
        try "<body>other</body>".write(to: sibling, atomically: true, encoding: .utf8)
        let pane = BrowserPaneView(url: page, paneID: UUID(), allowLocalFile: true)
        defer {
            pane.prepareForDisposal()
            BrowserPaneRegistry.shared.unregister(pane.paneID)
        }
        func waitForJS(_ script: String, _ expected: String) async -> String? {
            var last: String?
            for _ in 0..<100 {
                last = try? await pane.evaluateJS(script)
                if last == expected { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return last
        }
        let ready = await waitForJS("String(document.readyState === 'complete' && !!document.getElementById('toc'))", "true")
        XCTAssertEqual(ready, "true")

        _ = try await pane.evaluateJS("document.getElementById('toc').click(); 'ok'")
        let hash = await waitForJS("location.hash", "#part")
        XCTAssertEqual(hash, "#part")

        _ = try await pane.evaluateJS("document.getElementById('other').click(); 'ok'")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(pane.webView.url?.lastPathComponent, "report.html")
    }
}
