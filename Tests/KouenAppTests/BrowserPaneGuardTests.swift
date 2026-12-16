import Foundation
import XCTest

/// Regression guards for browser pane and tab bugs ported from
/// `Tests/robot/browser_pane_bugs.robot`.
/// - Bug 1: Browser reloads on tab switch (WKWebView not cached)
/// - Bug 2: CMD+SHIFT+N creates tab from stale snapshot
/// - Bug 3: Browser shows blank after reattach (no redraw trigger)
final class BrowserPaneGuardTests: XCTestCase {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func readRepoFile(_ relativePath: String) throws -> String {
        let url = Self.repoRoot.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testBug1BrowserPaneReuseOnRebuild() throws {
        let contentArea = try readRepoFile("Apps/Kouen/Sources/KouenApp/UI/Chrome/ContentAreaViewController.swift")
        XCTAssertTrue(
            contentArea.contains("existingBrowserPanes"),
            "PaneContainerView must track existing browser panes for reuse"
        )
        XCTAssertTrue(
            contentArea.contains("collectBrowserPanes()"),
            "Must collect browser panes before teardown"
        )

        let bic = try readRepoFile("Apps/Kouen/Sources/KouenApp/UI/Chrome/BrowserIntegrationController.swift")
        XCTAssertTrue(
            bic.contains("panes.removeValue(forKey: leaf.id)"),
            "BrowserIntegrationController must reuse cached BrowserPaneView by pane ID"
        )
    }

    func testBug1BrowserPaneDeferredUnregister() throws {
        let content = try readRepoFile("Apps/Kouen/Sources/KouenApp/UI/Chrome/BrowserPaneView.swift")
        XCTAssertTrue(
            content.contains("asyncAfter"),
            "viewWillMove must defer unregister to survive rebuild cycle"
        )
        XCTAssertFalse(
            content.contains("BrowserPaneRegistry.shared.unregister(self.paneID)"),
            "Must NOT unregister synchronously in viewWillMove(toWindow:nil)"
        )
    }

    func testBug2NewSessionSyncsBeforeReadingActiveTab() throws {
        let content = try readRepoFile("Apps/Kouen/Sources/KouenApp/UI/Chrome/MainMenuBuilder.swift")
        XCTAssertTrue(
            content.contains("coordinator.syncFromDaemon()"),
            "newSession must call syncFromDaemon before addSession"
        )

        let lines = content.components(separatedBy: "\n")
        guard let funcIndex = lines.firstIndex(where: { $0.contains("func newSession") }) else {
            XCTFail("func newSession not found in MainMenuBuilder.swift")
            return
        }
        let endIndex = min(funcIndex + 10, lines.count - 1)
        let slice = lines[funcIndex...endIndex].joined(separator: "\n")

        XCTAssertTrue(
            slice.contains("syncFromDaemon"),
            "syncFromDaemon must be inside newSession() function"
        )
        XCTAssertTrue(
            slice.contains("addSession"),
            "addSession must follow syncFromDaemon in newSession()"
        )
    }

    func testBug2TabBarNewTabAlsoSyncs() throws {
        let content = try readRepoFile("Apps/Kouen/Sources/KouenApp/UI/Chrome/ContentAreaViewController.swift")
        guard let funcRange = content.range(of: "func tabBarDidRequestNewTab()") else {
            XCTFail("func tabBarDidRequestNewTab() not found in ContentAreaViewController.swift")
            return
        }
        let slice = String(content[funcRange.lowerBound...].prefix(300))
        XCTAssertTrue(
            slice.contains("syncFromDaemon()"),
            "tabBarDidRequestNewTab must sync before creating session"
        )
    }

    func testBug3BrowserPaneForcesRedrawOnReattach() throws {
        let content = try readRepoFile("Apps/Kouen/Sources/KouenApp/UI/Chrome/BrowserPaneView.swift")
        XCTAssertTrue(
            content.contains("viewDidMoveToSuperview"),
            "Must override viewDidMoveToSuperview for redraw trigger"
        )
        XCTAssertTrue(
            content.contains("setNeedsDisplay"),
            "Must call setNeedsDisplay on webView after reattach"
        )
        XCTAssertTrue(
            content.contains("evaluateJavaScript"),
            "Must evaluate trivial JS to wake WKWebView compositor"
        )
    }
}
