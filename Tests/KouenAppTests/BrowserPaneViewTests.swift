import AppKit
import JavaScriptCore
import XCTest
import WebKit
import KouenCore
@testable import KouenApp

@MainActor
final class BrowserPaneViewTests: XCTestCase {
    func test_TS_2310_FE_UT_disposalClearsSavedURL() {
        let id = UUID()
        let key = "browserPane.\(id.uuidString).url"
        let pane = BrowserPaneView(url: URL(string: "about:blank")!, paneID: id,
                                   webView: MockWebView(frame: .zero, configuration: WKWebViewConfiguration()))
        UserDefaults.standard.set("https://example.com", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        pane.prepareForDisposal()
        XCTAssertNil(UserDefaults.standard.object(forKey: key))
    }
    func testURLBarUpdatesOnCommitAndFinish() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)

        // Simulating didCommit
        paneView.webView(mockWebView, didCommit: nil)
        // Verify URL text field matches testURL
        XCTAssertEqual(paneView.urlTextField.stringValue, "https://example.com/test")

        // Simulating didFinish
        let finishURL = URL(string: "https://example.com/finish")!
        mockWebView.mockURL = finishURL
        paneView.webView(mockWebView, didFinish: nil)
        XCTAssertEqual(paneView.urlTextField.stringValue, "https://example.com/finish")
    }

    // Regression for the black screen during load: WKWebView is transparent
    // (drawsBackground=false) so the container's solid terminalBackground canvas shows
    // through until WebKit actually composites the page. Waiting solely for didFinish
    // leaves the pane pitch black while heavy subresources (JS bundles, stylesheets)
    // are being fetched on slow networks or large pages. didCommit must also force
    // that compositor commit so initial HTML paint appears immediately.
    func testDidCommitTriggersCompositorKickToForcePaint() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL
        mockWebView.allowsMagnification = true

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)
        paneView.webView(mockWebView, didCommit: nil)

        XCTAssertFalse(mockWebView.setMagnificationCalls.isEmpty,
            "didCommit should kick the compositor so initial HTML paint is not stuck black waiting for didFinish")
    }

    func testBackToBackCompositorKicksDoNotDropOrDriftMagnification() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL
        mockWebView.allowsMagnification = true

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)
        paneView.webView(mockWebView, didCommit: nil)
        mockWebView.setMagnificationCalls.removeAll()

        // didFinish arriving immediately (< 50ms) after didCommit must still kick
        // the compositor rather than being dropped by an in-flight guard.
        paneView.webView(mockWebView, didFinish: nil)
        XCTAssertFalse(mockWebView.setMagnificationCalls.isEmpty,
            "didFinish arriving within 50ms of didCommit must still kick the compositor")

        let settled = expectation(description: "magnification restored to base")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { settled.fulfill() }
        wait(for: [settled], timeout: 1)

        XCTAssertEqual(mockWebView.setMagnificationCalls.last?.magnification ?? 0, 1.0, accuracy: 0.0001,
            "Magnification must restore to the original base value without drifting")
    }

    func testViewDidMoveToWindowTriggersForceRepaint() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL
        mockWebView.allowsMagnification = true

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        mockWebView.evaluateJavaScriptCalls.removeAll()

        window.contentView?.addSubview(paneView)

        XCTAssertFalse(mockWebView.evaluateJavaScriptCalls.isEmpty,
            "Moving to window must trigger forceRepaint() to wake WKWebView's compositor")
    }

    func testDidCommitUpdatesTabTitleWhenAvailable() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://github.com/Vit129/My-Investment-Port/pull/112")!
        mockWebView.mockURL = testURL
        mockWebView.mockTitle = "PR #112 · Vit129"

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)
        paneView.webView(mockWebView, didCommit: nil)

        XCTAssertEqual(paneView.activeTabTitle, "PR #112 · Vit129")
    }

    // Regression for the intermittent fully-black content area: WKWebView is
    // deliberately transparent (drawsBackground=false) so the container's solid
    // terminalBackground canvas shows through until WebKit actually composites the
    // page. didFinish must force that compositor commit (kickCompositorRelayout) so
    // a page that finishes loading but loses the paint race doesn't stay black
    // until a manual reload.
    func testDidFinishTriggersCompositorKickToForcePaint() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL
        mockWebView.allowsMagnification = true

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)
        paneView.webView(mockWebView, didFinish: nil)

        XCTAssertFalse(mockWebView.setMagnificationCalls.isEmpty,
            "didFinish should kick the compositor so a completed load can't stay stuck black")
    }

    // Regression: closing the active tab removed its web view from the stack before
    // selectTab() looked up that web view's slot, so the next tab was never inserted
    // and the content area stayed black.
    func testClosingActiveTabAttachesRemainingTabWebView() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let paneView = BrowserPaneView(url: URL(string: "https://example.com/first")!, paneID: UUID(), webView: mockWebView)
        let closing = paneView.createTab(url: URL(string: "https://example.com/second")!, skipLoad: true)

        paneView.closeTab(at: 1)

        XCTAssertTrue(paneView.webView === mockWebView)
        XCTAssertNotNil(mockWebView.superview, "the remaining tab's web view must be back in the pane")
        XCTAssertNil(closing.superview, "the closed tab's web view must be detached")
    }

    // Regression: a tab opened via createTab() (Cmd+T, or a link/window.open that pops
    // a new tab) must also get allowsMagnification=true, same as the pane's first tab —
    // otherwise kickCompositorRelayout()'s guard silently no-ops for it forever, and no
    // amount of reload can fix its stuck-black first paint.
    func test_TS_2311_FE_UT_closingEarlierTabKeepsSelectionAndDisposesClosedWebView() {
        let first = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let url = URL(string: "about:blank")!
        let pane = BrowserPaneView(url: url, paneID: UUID(), webView: first)
        let selected = pane.createTab(url: url, skipLoad: true)
        pane.createTab(url: url, skipLoad: true)
        pane.selectTab(at: 1)

        pane.closeTab(at: 0)

        XCTAssertTrue(pane.webView === selected)
        XCTAssertTrue(first.stopLoadingCalled)
        XCTAssertNil(first.navigationDelegate)
        XCTAssertNil(first.uiDelegate)
        XCTAssertNil(first.superview)
    }

    // Regression: a blocked scheme used to append and select an empty tab next to the error banner.
    func testCreateTabWithBlockedSchemeKeepsCurrentTabAndAddsNone() {
        let first = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let pane = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID(), webView: first)
        let before = pane.tabCount

        let returned = pane.createTab(url: URL(string: "file:///etc/passwd")!)

        XCTAssertEqual(pane.tabCount, before)
        XCTAssertTrue(returned === first)
        XCTAssertTrue(pane.webView === first)
    }

    func test_TS_2312_FE_UT_backgroundNavigationKeepsActiveToolbar() {
        let first = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let url = URL(string: "about:blank")!
        let pane = BrowserPaneView(url: url, paneID: UUID(), webView: first)
        pane.createTab(url: url, skipLoad: true)
        pane.navigate(to: url)
        first.mockURL = URL(string: "https://example.com/background")!

        pane.webView(first, didCommit: nil)
        XCTAssertEqual(pane.urlTextField.stringValue, url.absoluteString)
        pane.webView(first, didFinish: nil)
        XCTAssertEqual(pane.urlTextField.stringValue, url.absoluteString)
        pane.webView(first, didFailProvisionalNavigation: nil,
                     withError: URLError(.cannotConnectToHost))
        XCTAssertTrue(pane.errorBanner.isHidden)
    }

    func testCreateTabSetsAllowsMagnificationForCompositorKick() {
        let testURL = URL(string: "https://example.com/test")!
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        mockWebView.mockURL = testURL
        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)

        let newTabWebView = paneView.createTab(url: URL(string: "https://example.com/new-tab")!)

        XCTAssertTrue(newTabWebView.allowsMagnification,
            "createTab()'s webview must allow magnification, or the compositor kick in didFinish is a permanent no-op for this tab")
    }

    // Regression: WebKit asks the system AppSSO service before every navigation and has no
    // timeout, so when that call never returns the page stays provisional (progress ~10%)
    // and the transparent web view shows the pane's black background. Kouen has no SSO
    // use, so every web view it creates must opt out: the warm pool, the fallback built at
    // open time, and the extra tabs from createTab().
    func testBrowserWebViewsOptOutOfExtensibleSSO() {
        let blank = URL(string: "about:blank")!
        func ssoEnabled(_ web: WKWebView) -> Bool? {
            // WKPreferences declares this as `getter=_isExtensibleSSOEnabled`; KVC finds it
            // under that exact name (the bare key `extensibleSSOEnabled` is undefined).
            web.configuration.preferences.value(forKey: "_isExtensibleSSOEnabled") as? Bool
        }

        BrowserPaneRegistry.shared.prewarm()
        let pooledPane = BrowserPaneView(url: blank, paneID: UUID())
        let fallbackPane = BrowserPaneView(url: blank, paneID: UUID())
        let pooledWeb = pooledPane.webView
        let fallbackWeb = fallbackPane.webView
        let extraTabWeb = pooledPane.createTab(url: blank, skipLoad: true)

        XCTAssertEqual(ssoEnabled(pooledWeb), false, "web view from the warm pool must opt out of Extensible SSO")
        XCTAssertEqual(ssoEnabled(fallbackWeb), false, "web view created at open time must opt out of Extensible SSO")
        XCTAssertEqual(ssoEnabled(extraTabWeb), false, "createTab() web view must opt out of Extensible SSO")
    }

    // Regression for the black screen on tab switch: PaneLifecycleManager's fast path
    // reveals a cached (previously hidden) pane container by toggling `isHidden` alone,
    // never re-adding it to the view hierarchy — so WKWebView's remote layer can stay
    // stale/black unless something explicitly nudges its compositor. forceRepaint()
    // is that nudge; it must actually fire once the pane is attached to a real window.
    func testForceRepaintWakesWebViewWhenAttachedToWindow() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL
        mockWebView.allowsMagnification = true
        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView?.addSubview(paneView)
        mockWebView.evaluateJavaScriptCalls.removeAll()

        paneView.forceRepaint()

        XCTAssertFalse(mockWebView.evaluateJavaScriptCalls.isEmpty,
            "forceRepaint() must wake WKWebView's compositor once the pane is in a real window, or a revealed-from-cache tab stays black")
        // setNeedsDisplay/evaluateJavaScript alone don't force a synchronous compositor
        // commit — the magnification-nudge kick (already proven in didFinish, see
        // testDidFinishTriggersCompositorKickToForcePaint) must fire too.
        XCTAssertFalse(mockWebView.setMagnificationCalls.isEmpty,
            "forceRepaint() must also kick the compositor via magnification nudge, or a revealed-from-cache tab can still stay stuck black")
    }

    // Regression for the black screen on tab switch (both plain tab-bar clicks and
    // closeTab, which both funnel through selectTab): dbc950c3 only wired forceRepaint()
    // into viewDidMoveToSuperview() and PaneLifecycleManager's cache-reveal path — it
    // never touched selectTab()'s own webView swap, so switching back to a
    // previously-detached tab's WKWebView left its compositor layer stale/black with no
    // nudge to wake it.
    func testSelectTabWakesRevealedWebViewCompositor() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL
        mockWebView.allowsMagnification = true
        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView?.addSubview(paneView)

        // Open a second tab — mockWebView (tab 0) is now detached from the stack.
        _ = paneView.createTab(url: URL(string: "https://example.com/tab2")!)

        // createTab()'s own tab switch just kicked the compositor; let that in-flight
        // guard (compositorKickInFlight) clear before switching again, or the kick below
        // gets silently skipped for an unrelated reason and the test proves nothing.
        let settled = expectation(description: "compositor kick in-flight guard cleared")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { settled.fulfill() }
        wait(for: [settled], timeout: 1)

        mockWebView.evaluateJavaScriptCalls.removeAll()
        mockWebView.setMagnificationCalls.removeAll()

        // Switch back to tab 0 — reattaches mockWebView to the stack.
        paneView.selectTab(at: 0)

        XCTAssertFalse(mockWebView.evaluateJavaScriptCalls.isEmpty,
            "selectTab() must wake the revealed tab's WKWebView compositor, or switching back to a tab stays black")
        XCTAssertFalse(mockWebView.setMagnificationCalls.isEmpty,
            "selectTab() must also kick the compositor via magnification nudge, or the revealed tab can still stay stuck black")
    }

    // MARK: - Design Mode (M3)

    func testDesignModeButtonHasExpectedIdentifierAndTooltip() {
        let testURL = URL(string: "https://example.com/test")!
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        mockWebView.mockURL = testURL
        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)

        XCTAssertEqual(paneView.designModeButton.accessibilityIdentifier(), "browser-design-mode-button")
        XCTAssertNotNil(paneView.designModeButton.toolTip)
    }

    func testCssPropertyNameConvertsCamelCaseToKebabCase() {
        XCTAssertEqual(BrowserPaneView.cssPropertyName("backgroundColor"), "background-color")
        XCTAssertEqual(BrowserPaneView.cssPropertyName("fontSize"), "font-size")
        XCTAssertEqual(BrowserPaneView.cssPropertyName("color"), "color")
        XCTAssertEqual(BrowserPaneView.cssPropertyName("border"), "border")
    }

    func testCssSelectorPrefersID() {
        let info = BrowserPaneView.DesignModeElementInfo(tag: "button", id: "submit-btn", className: "btn btn-primary", styles: [:])
        XCTAssertEqual(BrowserPaneView.cssSelector(for: info), "#submit-btn")
    }

    func testCssSelectorFallsBackToTagAndAllClasses() {
        let info = BrowserPaneView.DesignModeElementInfo(tag: "button", id: "", className: "btn btn-primary", styles: [:])
        XCTAssertEqual(BrowserPaneView.cssSelector(for: info), "button.btn.btn-primary")
    }

    func testCssSelectorFallsBackToBareTagWhenNoIdOrClass() {
        let info = BrowserPaneView.DesignModeElementInfo(tag: "div", id: "", className: "", styles: [:])
        XCTAssertEqual(BrowserPaneView.cssSelector(for: info), "div")
    }

    func testCssSelectorPrefersUniqueSelectorPath() {
        let info = BrowserPaneView.DesignModeElementInfo(
            tag: "h2",
            id: "",
            className: "",
            styles: [:],
            selectorPath: "div.card:nth-of-type(2) > h2"
        )
        XCTAssertEqual(BrowserPaneView.cssSelector(for: info), "div.card:nth-of-type(2) > h2")
    }

    func testDesignModeElementInfoDecodesLegacyPayload() throws {
        let json = #"{"tag":"h2","id":"","className":"","styles":{"color":"rgb(255, 0, 0)"}}"#
        let info = try JSONDecoder().decode(BrowserPaneView.DesignModeElementInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.tag, "h2")
        XCTAssertNil(info.selectorPath)
        XCTAssertNil(info.textPreview)
        XCTAssertEqual(info.styles["color"], "rgb(255, 0, 0)")
    }

    func testDesignModeSubtitleAndPromptIncludeLocationAndChangedDiff() {
        let original = ["color": "rgb(242, 242, 245)", "fontSize": "24px"]
        let updated = ["color": "rgb(255, 0, 0)", "fontSize": "24px"]
        let info = BrowserPaneView.DesignModeElementInfo(
            tag: "h2",
            id: "",
            className: "",
            styles: original,
            selectorPath: "div.card:nth-of-type(2) > h2",
            textPreview: "Simulated Claude Artifact Embed",
            htmlSnippet: "<h2>Simulated Claude Artifact Embed</h2>",
            heading: "Release Dashboard Mock",
            url: "http://127.0.0.1:8765/artifact-preview.html"
        )
        let subtitle = BrowserPaneView.designModeSubtitle(info: info, pageURL: info.url ?? "")
        XCTAssertTrue(subtitle.contains("\"Simulated Claude Artifact Embed\""))
        XCTAssertTrue(subtitle.contains("section \"Release Dashboard Mock\""))
        XCTAssertTrue(subtitle.contains("127.0.0.1/artifact-preview.html"))

        let prompt = BrowserPaneView.formatDesignModePrompt(
            info: info,
            selector: BrowserPaneView.cssSelector(for: info),
            pageURL: info.url ?? "",
            originalStyles: original,
            currentStyles: updated
        )
        XCTAssertTrue(prompt.contains("Page: http://127.0.0.1:8765/artifact-preview.html"))
        XCTAssertTrue(prompt.contains("Section: \"Release Dashboard Mock\""))
        XCTAssertTrue(prompt.contains("Target Element: `div.card:nth-of-type(2) > h2`"))
        XCTAssertTrue(prompt.contains("Text: \"Simulated Claude Artifact Embed\""))
        XCTAssertTrue(prompt.contains("<h2>Simulated Claude Artifact Embed</h2>"))
        XCTAssertTrue(prompt.contains("Updated CSS (changed properties only):"))
        XCTAssertTrue(prompt.contains("color: rgb(255, 0, 0); /* was: rgb(242, 242, 245) */"))
        XCTAssertFalse(prompt.contains("font-size:"))
    }

    func testDesignModePromptFallsBackToAllStylesWhenUnchanged() {
        let styles = ["color": "rgb(242, 242, 245)", "fontSize": "24px"]
        let info = BrowserPaneView.DesignModeElementInfo(tag: "h2", id: "", className: "", styles: styles)
        let prompt = BrowserPaneView.formatDesignModePrompt(
            info: info,
            selector: "div.card > h2",
            pageURL: "",
            originalStyles: styles,
            currentStyles: styles
        )
        XCTAssertTrue(prompt.contains("Current CSS:"))
        XCTAssertTrue(prompt.contains("color: rgb(242, 242, 245);"))
        XCTAssertTrue(prompt.contains("font-size: 24px;"))
    }

    func testViewSourceButtonVisibleOnlyForLocalHTML() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)
        paneView.webView(mockWebView, didCommit: nil)
        XCTAssertTrue(paneView.viewSourceButton.isHidden, "remote URL should not show View Source")

        let fileURL = URL(fileURLWithPath: "/tmp/report.html")
        mockWebView.mockURL = fileURL
        paneView.webView(mockWebView, didCommit: nil)
        XCTAssertFalse(paneView.viewSourceButton.isHidden, "local .html file:// URL should show View Source")
    }

    func testRemovePaneNodeCollapsesBranch() {
        let coordinator = SessionCoordinator.shared.splitPaneCoordinator
        let firstBrowserID = UUID()
        let secondBrowserID = UUID()
        let termLeaf = PaneLeaf()

        // Test split: [ firstBrowser | [ secondBrowser | termLeaf ] ]
        let innerBranch = PaneNode.branch(
            direction: .vertical,
            ratio: 0.5,
            first: .browser(BrowserLeaf(id: secondBrowserID, url: URL(string: "https://example.com/2")!)),
            second: .leaf(termLeaf)
        )

        var root = PaneNode.branch(
            direction: .horizontal,
            ratio: 0.5,
            first: .browser(BrowserLeaf(id: firstBrowserID, url: URL(string: "https://example.com/1")!)),
            second: innerBranch
        )

        // 1. Remove secondBrowserID, should collapse innerBranch to just termLeaf
        let removedSecond = coordinator.removePaneNode(paneID: secondBrowserID, from: &root)
        XCTAssertTrue(removedSecond)

        // Verify root is now: [ firstBrowser | termLeaf ]
        guard case let .branch(_, _, firstNode, secondNode) = root else {
            XCTFail("Root should still be a branch after nested collapse")
            return
        }
        XCTAssertEqual(firstNode.paneID, firstBrowserID)
        XCTAssertEqual(secondNode.paneID, termLeaf.id)

        // 2. Remove firstBrowserID, should collapse the whole tree to just termLeaf
        let removedFirst = coordinator.removePaneNode(paneID: firstBrowserID, from: &root)
        XCTAssertTrue(removedFirst)
        XCTAssertEqual(root.paneID, termLeaf.id)
    }

    func testOpenBrowserPaneReusesExistingBrowserPaneInTab() {
        let initialURL = URL(string: "https://example.com/initial")!
        let newURL = URL(string: "https://example.com/new-pr")!
        let browserPaneID = UUID()

        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let paneView = BrowserPaneView(url: initialURL, paneID: browserPaneID, webView: mockWebView)
        BrowserPaneRegistry.shared.register(paneView)
        defer {
            BrowserPaneRegistry.shared.unregister(browserPaneID)
        }

        let browserLeaf = BrowserLeaf(id: browserPaneID, url: initialURL)
        let tab = Tab(id: TabID(), cwd: "/tmp", rootPane: .browser(browserLeaf))
        let session = SessionGroup(id: SessionID(), tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: WorkspaceID(), name: "Test", sessions: [session], activeSessionID: session.id)
        let snapshot = SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id)

        SessionCoordinator.shared.daemonSyncService.applyLocalSnapshot(snapshot)

        XCTAssertEqual(paneView.tabCount, 1)

        let returnedPaneID = SessionCoordinator.shared.splitPaneCoordinator.openBrowserPane(
            url: newURL,
            direction: .horizontal
        )

        XCTAssertEqual(returnedPaneID, browserPaneID, "Should reuse the existing browser pane ID")
        XCTAssertEqual(paneView.tabCount, 2, "Should create a new tab in the existing browser pane instead of splitting")
    }

    func testBrowserPaneHitTestAndActions() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = paneView

        // Force layout
        window.contentView?.layoutSubtreeIfNeeded()
        paneView.layoutSubtreeIfNeeded()

        // Assert initial state: errorBanner is hidden
        XCTAssertTrue(paneView.errorBanner.isHidden)
        XCTAssertEqual(paneView.errorBannerHeightConstraint?.constant, 0)

        // Compute center point of closePaneButton
        let closeCenter = CGPoint(x: paneView.closePaneButton.bounds.midX, y: paneView.closePaneButton.bounds.midY)
        guard let superview = paneView.superview else {
            XCTFail("Expected paneView to have a superview")
            return
        }
        let closeCenterInSuper = superview.convert(closeCenter, from: paneView.closePaneButton)
        let hitViewClose = paneView.hitTest(closeCenterInSuper)
        XCTAssertNotNil(hitViewClose)
        XCTAssertTrue(hitViewClose === paneView.closePaneButton || hitViewClose!.isDescendant(of: paneView.closePaneButton))
        XCTAssertNotEqual(hitViewClose, paneView.errorDismissButton)
        XCTAssertFalse(hitViewClose!.isDescendant(of: paneView.errorDismissButton))

        // Compute center point of reloadStopButton
        let reloadCenter = CGPoint(x: paneView.reloadStopButton.bounds.midX, y: paneView.reloadStopButton.bounds.midY)
        let reloadCenterInSuper = superview.convert(reloadCenter, from: paneView.reloadStopButton)
        let hitViewReload = paneView.hitTest(reloadCenterInSuper)
        XCTAssertNotNil(hitViewReload)
        XCTAssertTrue(hitViewReload === paneView.reloadStopButton || hitViewReload!.isDescendant(of: paneView.reloadStopButton))

        // Action test: close pane
        var closeCalled = false
        paneView.onClosePaneRequested = {
            closeCalled = true
        }
        paneView.closePaneButton.performClick(nil)
        XCTAssertTrue(closeCalled)

        // Action test: reload click when webView is not loading
        mockWebView.mockIsLoading = false
        paneView.reloadStopButton.performClick(nil)
        XCTAssertTrue(mockWebView.reloadCalled)

        // Action test: stop click when webView is loading
        mockWebView.mockIsLoading = true
        paneView.webView(mockWebView, didStartProvisionalNavigation: nil)
        paneView.reloadStopButton.performClick(nil)
        XCTAssertTrue(mockWebView.stopLoadingCalled)
    }

    func testDisposingUnclaimedBrowserPaneReleasesPaneAndKeepsReusedPaneAlive() {
        let closedID = UUID()
        let keptID = UUID()
        var controller: BrowserIntegrationController?
        var didStopClosedWebView = false
        var closedDelegatesWereCleared = false
        weak var releasedPane: BrowserPaneView?
        weak var reusedPane: BrowserPaneView?
        let host = NSView()

        autoreleasepool {
            let closedWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
            let keptWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
            let closedPane = BrowserPaneView(
                url: URL(string: "https://example.com/closed")!, paneID: closedID, webView: closedWebView
            )
            let keptPane = BrowserPaneView(
                url: URL(string: "https://example.com/kept")!, paneID: keptID, webView: keptWebView
            )
            releasedPane = closedPane
            reusedPane = keptPane

            controller = BrowserIntegrationController(existingPanes: [closedID: closedPane, keptID: keptPane])
            controller?.buildNode(
                BrowserLeaf(id: keptID, url: URL(string: "https://example.com/kept")!), into: host
            )
            controller?.disposeUnclaimedPanes()
            didStopClosedWebView = closedWebView.stopLoadingCalled
            closedDelegatesWereCleared = closedWebView.navigationDelegate == nil && closedWebView.uiDelegate == nil
        }

        XCTAssertTrue(didStopClosedWebView)
        XCTAssertTrue(closedDelegatesWereCleared)
        XCTAssertNil(releasedPane, "the closed pane must be released after its references are dropped")
        XCTAssertNotNil(reusedPane, "the browser pane retained by the new tree must stay alive")
        XCTAssertTrue(controller?.collectBrowserPanes(in: host)[keptID] === reusedPane)
        XCTAssertTrue(reusedPane?.webView.navigationDelegate === reusedPane)
    }

    func testDidFinishAndCommitFallBackToHostWhenWebViewTitleIsEmptyString() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://github.com/Vit129/space-")!
        mockWebView.mockURL = testURL
        // WKWebView returns "" (empty string, not nil) when <title> is missing or not yet parsed.
        mockWebView.mockTitle = ""

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)
        paneView.webView(mockWebView, didFinish: nil)

        XCTAssertEqual(paneView.activeTabTitle, "github.com",
            "Empty webView.title must fall back to URL host instead of leaving the tab stuck at 'New Tab'")
    }

    func testProgressLineHidesOnFinishAndFail() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)
        paneView.webView(mockWebView, didStartProvisionalNavigation: nil)
        XCTAssertTrue(paneView.progressLine.isShowingProgress,
            "didStartProvisionalNavigation must mark progressLine as showing")

        paneView.webView(mockWebView, didFinish: nil)
        XCTAssertFalse(paneView.progressLine.isShowingProgress,
            "didFinish must hide progressLine so it does not stay stuck blue after load completes")

        paneView.webView(mockWebView, didStartProvisionalNavigation: nil)
        XCTAssertTrue(paneView.progressLine.isShowingProgress)
        paneView.webView(mockWebView, didFailProvisionalNavigation: nil, withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        XCTAssertFalse(paneView.progressLine.isShowingProgress,
            "didFailProvisionalNavigation must hide progressLine")
    }

    func testWebViewAndProgressLineSpanFullPaneWidthAfterLayout() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let testURL = URL(string: "https://example.com/test")!
        mockWebView.mockURL = testURL

        let paneView = BrowserPaneView(url: testURL, paneID: UUID(), webView: mockWebView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = paneView
        window.contentView?.layoutSubtreeIfNeeded()
        paneView.layoutSubtreeIfNeeded()

        XCTAssertEqual(paneView.webView.frame.width, 600, accuracy: 0.5,
            "webView must be pinned to the full width of mainStack")
        XCTAssertEqual(paneView.progressLine.frame.width, 600, accuracy: 0.5,
            "progressLine must be pinned to the full width of mainStack")
    }

    func testFilterCookiesScopesToCurrentDomainAndRedactsHTTPOnlyValues() throws {
        let sameDomainJS = try XCTUnwrap(HTTPCookie(properties: [
            .name: "prefs", .value: "dark", .domain: "app.example.com", .path: "/",
        ]))
        let parentDomainHTTPOnly = try XCTUnwrap(HTTPCookie(properties: [
            .name: "sid", .value: "super-secret-token", .domain: ".example.com", .path: "/",
            .secure: "TRUE", HTTPCookiePropertyKey("HttpOnly"): "TRUE",
        ]))
        let otherDomain = try XCTUnwrap(HTTPCookie(properties: [
            .name: "other", .value: "leak", .domain: "evil.com", .path: "/",
        ]))

        let filtered = BrowserPaneView.filterCookies(
            [sameDomainJS, parentDomainHTTPOnly, otherDomain],
            forPageURL: URL(string: "https://app.example.com/dashboard")!
        )

        XCTAssertEqual(filtered.map(\.name), ["prefs", "sid"],
            "Cookies for unrelated domains must be excluded")
        XCTAssertEqual(filtered[0].value, "dark")
        XCTAssertFalse(filtered[0].isHTTPOnly)
        XCTAssertEqual(filtered[1].name, "sid")
        XCTAssertEqual(filtered[1].value, "", "HttpOnly cookie values must never be returned")
        XCTAssertTrue(filtered[1].isHTTPOnly)
        XCTAssertTrue(filtered[1].isSecure)
        XCTAssertTrue(BrowserPaneView.filterCookies([sameDomainJS], forPageURL: URL(string: "about:blank")!).isEmpty)
    }

    func testFilterCookiesEnforcesSecureFlagAndRFC6265PathMatching() throws {
        let secureCookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "sec", .value: "1", .domain: "app.example.com", .path: "/", .secure: "TRUE",
        ]))
        let plainCookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "plain", .value: "2", .domain: "app.example.com", .path: "/",
        ]))
        let appCookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "app", .value: "3", .domain: "app.example.com", .path: "/app",
        ]))
        let appSlashCookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "appslash", .value: "4", .domain: "app.example.com", .path: "/app/",
        ]))
        let adminCookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "admin", .value: "5", .domain: "app.example.com", .path: "/admin",
        ]))

        let all = [secureCookie, plainCookie, appCookie, appSlashCookie, adminCookie]

        // Plain HTTP must drop Secure cookies
        XCTAssertEqual(
            BrowserPaneView.filterCookies(all, forPageURL: URL(string: "http://app.example.com/")!).map(\.name),
            ["plain"]
        )
        // HTTPS at root keeps secure + "/" but not "/app", "/app/", "/admin"
        XCTAssertEqual(
            BrowserPaneView.filterCookies(all, forPageURL: URL(string: "https://app.example.com")!).map(\.name),
            ["sec", "plain"]
        )
        // "/app" matches "/app" and "/" but NOT "/app/"
        XCTAssertEqual(
            BrowserPaneView.filterCookies(all, forPageURL: URL(string: "https://app.example.com/app")!).map(\.name),
            ["sec", "plain", "app"]
        )
        // "/app/settings" matches "/", "/app", and "/app/"
        XCTAssertEqual(
            BrowserPaneView.filterCookies(all, forPageURL: URL(string: "https://app.example.com/app/settings")!).map(\.name),
            ["sec", "plain", "app", "appslash"]
        )
        // "/apple" must NOT match "/app" or "/app/"
        XCTAssertEqual(
            BrowserPaneView.filterCookies(all, forPageURL: URL(string: "https://app.example.com/apple")!).map(\.name),
            ["sec", "plain"]
        )
    }

    func testNavigateAllowsOnlyHTTPHTTPSAndAboutBlank() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let paneView = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID(), webView: mockWebView)
        mockWebView.loadCalls.removeAll()
        mockWebView.loadFileURLCalls.removeAll()

        XCTAssertFalse(paneView.navigate(to: URL(fileURLWithPath: "/etc/passwd")))
        XCTAssertFalse(paneView.errorBanner.isHidden)
        XCTAssertTrue(mockWebView.loadCalls.isEmpty)
        XCTAssertTrue(mockWebView.loadFileURLCalls.isEmpty)

        XCTAssertFalse(paneView.navigate(to: URL(string: "javascript:alert(1)")!))
        XCTAssertFalse(paneView.errorBanner.isHidden)
        XCTAssertTrue(mockWebView.loadCalls.isEmpty)

        XCTAssertTrue(paneView.navigate(to: URL(string: "https://example.com")!))
        XCTAssertTrue(paneView.errorBanner.isHidden)
        XCTAssertTrue(paneView.navigate(to: URL(string: "http://localhost:3000")!))
        XCTAssertTrue(paneView.navigate(to: URL(string: "about:blank")!))
        XCTAssertEqual(mockWebView.loadCalls.count, 3)
    }

    func testCreateTabBlocksDisallowedURLSchemesAndAllowsSafeSchemes() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let paneView = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID(), webView: mockWebView)

        let fileTab = paneView.createTab(url: URL(fileURLWithPath: "/etc/passwd"))
        XCTAssertFalse(paneView.errorBanner.isHidden)
        XCTAssertNil(fileTab.url)

        let jsTab = paneView.createTab(url: URL(string: "javascript:alert(1)")!)
        XCTAssertFalse(paneView.errorBanner.isHidden)
        XCTAssertNil(jsTab.url)

        let blankTab = paneView.createTab(url: URL(string: "about:blank")!)
        XCTAssertNotNil(blankTab)
    }

    func testDecidePolicyForCancelsDisallowedSchemesAndAllowsSafeSchemes() {
        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let paneView = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID(), webView: mockWebView)

        func policy(for urlString: String) -> WKNavigationActionPolicy {
            let action = MockNavigationAction(url: URL(string: urlString)!)
            var decided: WKNavigationActionPolicy?
            paneView.webView(mockWebView, decidePolicyFor: action) { policy in
                decided = policy
            }
            return decided ?? .allow
        }

        XCTAssertEqual(policy(for: "file:///etc/passwd"), .cancel)
        XCTAssertFalse(paneView.errorBanner.isHidden)
        XCTAssertEqual(policy(for: "javascript:alert(1)"), .cancel)
        XCTAssertEqual(policy(for: "data:text/html,<h1>hi</h1>"), .cancel)

        XCTAssertEqual(policy(for: "https://example.com/path"), .allow)
        XCTAssertEqual(policy(for: "http://localhost:3000"), .allow)
        XCTAssertEqual(policy(for: "about:blank"), .allow)
    }

    func testDecidePolicyForSubframeAllowsSrcdocBlobDataAndSuppressesBannerOnBlockedSubframe() {
        let srcdoc = BrowserPaneView.navigationActionPolicy(for: URL(string: "about:srcdoc")!, isMainFrame: false)
        XCTAssertEqual(srcdoc.policy, .allow)
        XCTAssertNil(srcdoc.blockedScheme)

        let blob = BrowserPaneView.navigationActionPolicy(for: URL(string: "blob:https://example.com/1234-5678")!, isMainFrame: false)
        XCTAssertEqual(blob.policy, .allow)
        XCTAssertNil(blob.blockedScheme)

        let data = BrowserPaneView.navigationActionPolicy(for: URL(string: "data:text/html,<h1>hi</h1>")!, isMainFrame: false)
        XCTAssertEqual(data.policy, .allow)
        XCTAssertNil(data.blockedScheme)

        // Main frame must still block data: and show banner
        let mainData = BrowserPaneView.navigationActionPolicy(for: URL(string: "data:text/html,<h1>hi</h1>")!, isMainFrame: true)
        XCTAssertEqual(mainData.policy, .cancel)
        XCTAssertEqual(mainData.blockedScheme, "data")

        // Dangerous schemes in subframes must still be cancelled, without triggering the main error banner
        let subframeFile = BrowserPaneView.navigationActionPolicy(for: URL(string: "file:///etc/passwd")!, isMainFrame: false)
        XCTAssertEqual(subframeFile.policy, .cancel)
        XCTAssertNil(subframeFile.blockedScheme)

        let subframeJS = BrowserPaneView.navigationActionPolicy(for: URL(string: "javascript:alert(1)")!, isMainFrame: false)
        XCTAssertEqual(subframeJS.policy, .cancel)
        XCTAssertNil(subframeJS.blockedScheme)
    }

    func testPrepareForDisposalUnregistersFromRegistryAndTearsDownWebView() {
        let paneID = PaneID()
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(
            WKUserScript(source: "window.__test = 1;", injectionTime: .atDocumentStart, forMainFrameOnly: false)
        )
        let mockWebView = MockWebView(frame: .zero, configuration: config)
        let paneView = BrowserPaneView(url: URL(string: "about:blank")!, paneID: paneID, webView: mockWebView)

        XCTAssertTrue(BrowserPaneRegistry.shared.get(paneID) === paneView)
        XCTAssertFalse(config.userContentController.userScripts.isEmpty)

        paneView.prepareForDisposal()

        XCTAssertNil(BrowserPaneRegistry.shared.get(paneID),
                     "prepareForDisposal must unregister the pane from BrowserPaneRegistry")
        XCTAssertTrue(config.userContentController.userScripts.isEmpty,
                      "prepareForDisposal must remove WKUserContentController user scripts")
        XCTAssertNil(mockWebView.navigationDelegate)
        XCTAssertNil(mockWebView.uiDelegate)
        XCTAssertTrue(mockWebView.stopLoadingCalled)
    }

    func testLiveStyleScriptRejectsUnknownPropsAndEscapesHostileValues() throws {
        XCTAssertNil(BrowserPaneView.liveStyleScript(prop: "color; alert(1)//", value: "red"))
        XCTAssertNil(BrowserPaneView.liveStyleScript(prop: "innerHTML", value: "<img src=x>"))

        let hostileValue = "red'; __pwned = true; '\r\n\"\\"
        let script = try XCTUnwrap(BrowserPaneView.liveStyleScript(prop: "color", value: hostileValue))
        let ctx = JSContext()!
        ctx.evaluateScript("""
        var __pwned = false;
        var __el = { style: {} };
        var document = { querySelector: function() { return __el; } };
        """)
        ctx.evaluateScript(script)
        XCTAssertNil(ctx.exception, "liveStyleScript must not produce JS syntax errors for hostile values")
        XCTAssertEqual(ctx.objectForKeyedSubscript("__pwned")?.toBool(), false)
        XCTAssertEqual(ctx.evaluateScript("__el.style.color")?.toString(), hostileValue)

        let mockWebView = MockWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let paneView = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID(), webView: mockWebView)
        mockWebView.evaluateJavaScriptCalls.removeAll()
        paneView.applyLiveStyle(prop: "notAllowedProp", value: "10px")
        awaitMainLoopTick()
        XCTAssertTrue(mockWebView.evaluateJavaScriptCalls.isEmpty)

        paneView.applyLiveStyle(prop: "color", value: "blue")
        awaitMainLoopTick()
        XCTAssertEqual(mockWebView.evaluateJavaScriptCalls.last, BrowserPaneView.liveStyleScript(prop: "color", value: "blue"))
    }

    private func awaitMainLoopTick() {
        let exp = expectation(description: "main task tick")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 1)
    }
}

private final class MockNavigationAction: WKNavigationAction {
    private let mockRequest: URLRequest

    init(url: URL) {
        self.mockRequest = URLRequest(url: url)
        super.init()
    }

    override var request: URLRequest {
        mockRequest
    }
}

private final class MockWebView: WKWebView {
    var mockURL: URL?
    override var url: URL? {
        return mockURL
    }

    var mockTitle: String?
    override var title: String? {
        return mockTitle
    }

    var mockIsLoading: Bool = false
    override var isLoading: Bool {
        return mockIsLoading
    }

    var reloadCalled = false
    override func reload() -> WKNavigation? {
        reloadCalled = true
        return nil
    }

    var loadCalls: [URLRequest] = []
    override func load(_ request: URLRequest) -> WKNavigation? {
        loadCalls.append(request)
        return nil
    }

    var loadFileURLCalls: [URL] = []
    override func loadFileURL(_ URL: URL, allowingReadAccessTo readAccessURL: URL) -> WKNavigation? {
        loadFileURLCalls.append(URL)
        return nil
    }

    var stopLoadingCalled = false
    override func stopLoading() {
        stopLoadingCalled = true
    }

    var setMagnificationCalls: [(magnification: CGFloat, centeredAt: CGPoint)] = []
    override func setMagnification(_ magnification: CGFloat, centeredAt point: CGPoint) {
        setMagnificationCalls.append((magnification, point))
    }

    var evaluateJavaScriptCalls: [String] = []
    override func evaluateJavaScript(_ javaScriptString: String, completionHandler: (@MainActor @Sendable (Any?, (any Error)?) -> Void)? = nil) {
        evaluateJavaScriptCalls.append(javaScriptString)
        completionHandler?(nil, nil)
    }
}
