import AppKit
import Foundation
import KouenIPC
@testable import KouenApp
import WebKit
import XCTest

@MainActor
final class BrowserReviewTests: XCTestCase {
    func testSelectionSanitizesAndTruncatesFields() {
        let selection = BrowserReviewSelection(
            url: "https://claude.ai/code/artifact/123\u{07}",
            quote: String(repeating: "x", count: 1_200) + "\u{1b}[201~",
            heading: "  Overview\u{07}  ",
            selector: "section.summary"
        )
        XCTAssertEqual(selection.url, "https://claude.ai/code/artifact/123")
        XCTAssertEqual(selection.quote.count, BrowserReviewSelection.maxQuoteCharacters)
        XCTAssertFalse(selection.quote.contains("\u{1b}"))
        XCTAssertEqual(selection.heading, "Overview")
        XCTAssertEqual(selection.selector, "section.summary")
    }

    func testDraftSendFormatsQuotedPromptAndKeepsNotesOpen() async {
        let target = UUID()
        let draft = BrowserReviewDraft()
        draft.beginComment(selection: BrowserReviewSelection(
            url: "https://claude.ai/code/artifact/abc",
            quote: "Header copy\nSecond line",
            heading: "Hero",
            selector: "h1.hero"
        ))
        XCTAssertTrue(draft.isComposing)
        XCTAssertTrue(draft.addNote(body: "Make this shorter\u{07}"))
        XCTAssertFalse(draft.isComposing)

        draft.notes.append(BrowserReviewNote(
            url: "https://claude.ai/code/artifact/abc",
            quote: "Old note",
            body: "Already handled",
            resolved: true
        ))

        let blocked = await draft.send(to: target, allowed: []) { _, _ in
            XCTFail("Unavailable target must block send")
            return true
        }
        XCTAssertEqual(blocked, .unavailable)

        var captured: String?
        let sent = await draft.send(to: target, allowed: [target]) { id, text in
            XCTAssertEqual(id, target)
            captured = text
            return true
        }
        XCTAssertEqual(sent, .sent)
        XCTAssertEqual(draft.notes.count, 2)
        XCTAssertFalse(draft.notes[0].resolved, "Sent notes remain open until user resolves them")
        XCTAssertTrue(captured?.contains("https://claude.ai/code/artifact/abc") == true)
        XCTAssertTrue(captured?.contains("section \"Hero\"") == true)
        XCTAssertTrue(captured?.contains("element `h1.hero`") == true)
        XCTAssertTrue(captured?.contains("> Header copy\n> Second line") == true)
        XCTAssertTrue(captured?.contains("Comment: Make this shorter") == true)
        XCTAssertFalse(captured?.contains("\u{07}") == true)
        XCTAssertFalse(captured?.contains("Already handled") == true)

        let failed = await draft.send(to: target, allowed: [target]) { _, _ in false }
        XCTAssertEqual(failed, .deliveryFailed)
        XCTAssertEqual(draft.notes.count, 2)
    }

    func testFormatPromptTruncatesOversizedPayload() {
        let note = BrowserReviewNote(
            url: "https://example.com/page",
            quote: String(repeating: "a", count: 800),
            body: String(repeating: "b", count: 800)
        )
        let prompt = BrowserReviewDraft.formatPrompt(entries: [note], maxBytes: 400)
        XCTAssertTrue(prompt.hasSuffix("[Remaining comments omitted due to size.]"))
        XCTAssertLessThanOrEqual(prompt.utf8.count, 450)
    }

    func testBrowserCommentScriptCapturesMainFrameSelectionAndHeading() {
        let pane = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID())
        defer { pane.prepareForDisposal() }

        let received = expectation(description: "main-frame comment received")
        var captured: BrowserReviewSelection?
        pane.onRequestCommentForTest = { selection in
            captured = selection
            received.fulfill()
        }

        let html = "<html><body><h1>Summary</h1><p class=\"lead\">Select this browser line.</p></body></html>"
        pane.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/report"))

        let deadline = Date().addingTimeInterval(6)
        func trigger() {
            pane.webView.evaluateJavaScript(
                """
                (() => {
                  const p = document.querySelector('p.lead');
                  if (!p || typeof window.__kouenTriggerBrowserComment !== 'function') return false;
                  const range = document.createRange();
                  range.selectNodeContents(p);
                  const sel = window.getSelection();
                  sel.removeAllRanges();
                  sel.addRange(range);
                  return window.__kouenTriggerBrowserComment();
                })()
                """
            ) { result, _ in
                if result as? Bool == true {
                    return
                }
                if Date() < deadline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { trigger() }
                } else {
                    XCTFail("Timed out waiting for __kouenTriggerBrowserComment")
                }
            }
        }
        trigger()

        wait(for: [received], timeout: 8)
        XCTAssertEqual(captured?.url, "https://example.com/report")
        XCTAssertEqual(captured?.heading, "Summary")
        XCTAssertEqual(captured?.selector, "p.lead")
        XCTAssertEqual(captured?.quote, "Select this browser line.")
    }

    func testBrowserCommentScriptForwardsRequestIntoNestedIframe() {
        let pane = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID())
        defer { pane.prepareForDisposal() }

        let received = expectation(description: "nested iframe comment received")
        var captured: BrowserReviewSelection?
        pane.onRequestCommentForTest = { selection in
            captured = selection
            received.fulfill()
        }

        let html = """
        <html><body>
          <iframe id="artifact" srcdoc="<html><body><h2>Artifact Section</h2><p id='target'>Nested artifact quote.</p></body></html>"></iframe>
        </body></html>
        """
        pane.webView.loadHTMLString(html, baseURL: URL(string: "https://claude.ai/code/artifacts"))

        let deadline = Date().addingTimeInterval(6)
        func trigger() {
            pane.webView.evaluateJavaScript(
                """
                (() => {
                  const frame = document.getElementById('artifact');
                  if (!frame || !frame.contentDocument || typeof window.__kouenTriggerBrowserComment !== 'function') return false;
                  const p = frame.contentDocument.getElementById('target');
                  if (!p) return false;
                  const sel = frame.contentWindow.getSelection();
                  const range = frame.contentDocument.createRange();
                  range.selectNodeContents(p);
                  sel.removeAllRanges();
                  sel.addRange(range);
                  window.getSelection().removeAllRanges();
                  window.__kouenTriggerBrowserComment();
                  return true;
                })()
                """
            ) { result, _ in
                if result as? Bool == true {
                    return
                }
                if Date() < deadline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { trigger() }
                } else {
                    XCTFail("Timed out waiting for nested iframe selection")
                }
            }
        }
        trigger()

        wait(for: [received], timeout: 8)
        XCTAssertEqual(captured?.url, "https://claude.ai/code/artifacts")
        XCTAssertEqual(captured?.heading, "Artifact Section")
        XCTAssertEqual(captured?.selector, "#target")
        XCTAssertEqual(captured?.quote, "Nested artifact quote.")
    }

    func testElementPickerCapturesNestedIframeIntoCommentsWithParentURL() {
        let pane = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID())
        defer { pane.prepareForDisposal() }

        let received = expectation(description: "nested iframe DOM element pinned")
        var captured: BrowserReviewSelection?
        pane.onRequestCommentForTest = { selection in
            captured = selection
            received.fulfill()
        }

        let html = """
        <html><body>
          <iframe id="artifact" srcdoc="<html><body><section class='panel'><h2>Phase 3</h2><h3>Summary Card</h3></section></body></html>"></iframe>
        </body></html>
        """
        pane.webView.loadHTMLString(html, baseURL: URL(string: "https://claude.ai/code/artifacts"))

        var activated = false
        let deadline = Date().addingTimeInterval(6)
        func trigger() {
            pane.webView.evaluateJavaScript(
                """
                (() => {
                  const frame = document.getElementById('artifact');
                  if (!frame || !frame.contentDocument || typeof window.__kouenSetElementPickerEnabled !== 'function') return 'loading';
                  const h3 = frame.contentDocument.querySelector('h3');
                  if (!h3) return 'loading';
                  if (!frame.contentDocument.getElementById('__kouenDesignOverlay')) return 'waiting-overlay';
                  h3.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
                  return 'clicked';
                })()
                """
            ) { result, _ in
                let state = result as? String ?? "loading"
                if state == "clicked" { return }
                if state == "waiting-overlay" && !activated {
                    activated = true
                    pane.designModeButton.performClick(nil)
                }
                if Date() < deadline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { trigger() }
                } else {
                    XCTFail("Timed out waiting for nested iframe element picker (state=\(state))")
                }
            }
        }
        trigger()

        wait(for: [received], timeout: 8)
        XCTAssertEqual(captured?.isElementPin, true)
        XCTAssertEqual(captured?.url, "https://claude.ai/code/artifacts")
        XCTAssertEqual(captured?.heading, "Phase 3")
        XCTAssertEqual(captured?.quote, "Summary Card")
        XCTAssertTrue(captured?.selector?.contains("section.panel > h3") == true, "got selector: \(captured?.selector ?? "nil")")
        XCTAssertEqual(captured?.htmlSnippet, "<h3>Summary Card</h3>")
        XCTAssertNotNil(captured?.styles?["color"])
    }

    func testElementPickerClearsStaleRefAcrossFramesWhenStartingNewPick() {
        let pane = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID())
        defer { pane.prepareForDisposal() }

        let html = """
        <html><body>
          <h1 id="main-target">Main Heading</h1>
          <iframe id="frame-a" srcdoc="<html><body><p id='target-a'>Frame A</p></body></html>"></iframe>
          <iframe id="frame-b" srcdoc="<html><body><p id='target-b'>Frame B</p></body></html>"></iframe>
        </body></html>
        """
        pane.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/frames"))

        let done = expectation(description: "all three picks verified")

        func pollJS(_ script: String, until check: @escaping (Any?) -> Bool, timeout: TimeInterval = 6, then next: @escaping (Any?) -> Void) {
            let deadline = Date().addingTimeInterval(timeout)
            func step() {
                pane.webView.evaluateJavaScript(script) { result, _ in
                    if check(result) {
                        next(result)
                    } else if Date() < deadline {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { step() }
                    } else {
                        XCTFail("Timed out waiting for JS condition; last=\(String(describing: result))")
                        done.fulfill()
                    }
                }
            }
            step()
        }

        // Wait until main + both iframes have injected the picker script.
        pollJS(
            """
            (() => {
              const fa = document.getElementById('frame-a');
              const fb = document.getElementById('frame-b');
              return Boolean(
                typeof window.__kouenSetElementPickerEnabled === 'function' &&
                fa && fa.contentDocument && fa.contentDocument.getElementById('target-a') &&
                fb && fb.contentDocument && fb.contentDocument.getElementById('target-b')
              );
            })()
            """,
            until: { $0 as? Bool == true }
        ) { _ in
            // 1. Pick in frame-a.
            var pickedA = false
            pane.onRequestCommentForTest = { _ in pickedA = true }
            pane.designModeButton.performClick(nil)
            pollJS(
                """
                (() => {
                  const fa = document.getElementById('frame-a');
                  return Boolean(fa && fa.contentDocument.getElementById('__kouenDesignOverlay'));
                })()
                """,
                until: { $0 as? Bool == true }
            ) { _ in
                pane.webView.evaluateJavaScript(
                    "document.getElementById('frame-a').contentDocument.getElementById('target-a').dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));"
                ) { _, _ in
                    // Wait for selection callback + overlay teardown.
                    pollJS(
                        "Boolean(!document.getElementById('__kouenDesignOverlay') && document.getElementById('frame-a').contentDocument.querySelectorAll('[data-kouen-design-ref]').length === 1)",
                        until: { pickedA && ($0 as? Bool == true) }
                    ) { _ in
                        // 2. Start a new pick and select in main frame; frame-a marker must be cleared.
                        var pickedMain = false
                        pane.onRequestCommentForTest = { _ in pickedMain = true }
                        pane.designModeButton.performClick(nil)
                        pollJS(
                            "Boolean(document.getElementById('__kouenDesignOverlay'))",
                            until: { $0 as? Bool == true }
                        ) { _ in
                            pane.webView.evaluateJavaScript(
                                "document.getElementById('main-target').dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));"
                            ) { _, _ in
                                pollJS(
                                    "Boolean(!document.getElementById('__kouenDesignOverlay'))",
                                    until: { pickedMain && ($0 as? Bool == true) }
                                ) { _ in
                                    pane.webView.evaluateJavaScript(
                                        """
                                        (() => {
                                          window.__kouenApplyElementStyle('color', 'rgb(1, 2, 3)');
                                          const fa = document.getElementById('frame-a').contentDocument;
                                          const fb = document.getElementById('frame-b').contentDocument;
                                          return {
                                            mainRefs: document.querySelectorAll('[data-kouen-design-ref]').length,
                                            frameARefs: fa.querySelectorAll('[data-kouen-design-ref]').length,
                                            frameBRefs: fb.querySelectorAll('[data-kouen-design-ref]').length,
                                            mainColor: document.getElementById('main-target').style.color,
                                            frameAColor: fa.getElementById('target-a').style.color
                                          };
                                        })()
                                        """
                                    ) { result, _ in
                                        let dict = result as? [String: Any]
                                        XCTAssertEqual(dict?["mainRefs"] as? Int, 1, "current pick in main frame must keep its marker")
                                        XCTAssertEqual(dict?["frameARefs"] as? Int, 0, "stale marker in frame-a must be cleared")
                                        XCTAssertEqual(dict?["frameBRefs"] as? Int, 0)
                                        XCTAssertEqual(dict?["mainColor"] as? String, "rgb(1, 2, 3)")
                                        XCTAssertEqual(dict?["frameAColor"] as? String, "", "live style edit must not touch previously picked frame-a element")

                                        // 3. Pick in frame-a again, then start a new pick and select in frame-b.
                                        var pickedA2 = false
                                        pane.onRequestCommentForTest = { _ in pickedA2 = true }
                                        pane.designModeButton.performClick(nil)
                                        pollJS(
                                            "Boolean(document.getElementById('frame-a').contentDocument.getElementById('__kouenDesignOverlay'))",
                                            until: { $0 as? Bool == true }
                                        ) { _ in
                                            pane.webView.evaluateJavaScript(
                                                "document.getElementById('frame-a').contentDocument.getElementById('target-a').dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));"
                                            ) { _, _ in
                                                pollJS(
                                                    "Boolean(!document.getElementById('__kouenDesignOverlay'))",
                                                    until: { pickedA2 && ($0 as? Bool == true) }
                                                ) { _ in
                                                    var pickedB = false
                                                    pane.onRequestCommentForTest = { _ in pickedB = true }
                                                    pane.designModeButton.performClick(nil)
                                                    pollJS(
                                                        "Boolean(document.getElementById('frame-b').contentDocument.getElementById('__kouenDesignOverlay'))",
                                                        until: { $0 as? Bool == true }
                                                    ) { _ in
                                                        pane.webView.evaluateJavaScript(
                                                            "document.getElementById('frame-b').contentDocument.getElementById('target-b').dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));"
                                                        ) { _, _ in
                                                            pollJS(
                                                                "Boolean(!document.getElementById('__kouenDesignOverlay'))",
                                                                until: { pickedB && ($0 as? Bool == true) }
                                                            ) { _ in
                                                                pane.webView.evaluateJavaScript(
                                                                    """
                                                                    (() => {
                                                                      const fa = document.getElementById('frame-a').contentDocument;
                                                                      const fb = document.getElementById('frame-b').contentDocument;
                                                                      return {
                                                                        mainRefs: document.querySelectorAll('[data-kouen-design-ref]').length,
                                                                        frameARefs: fa.querySelectorAll('[data-kouen-design-ref]').length,
                                                                        frameBRefs: fb.querySelectorAll('[data-kouen-design-ref]').length
                                                                      };
                                                                    })()
                                                                    """
                                                                ) { res2, _ in
                                                                    let d2 = res2 as? [String: Any]
                                                                    XCTAssertEqual(d2?["mainRefs"] as? Int, 0)
                                                                    XCTAssertEqual(d2?["frameARefs"] as? Int, 0, "stale marker in frame-a must be cleared when picking in frame-b")
                                                                    XCTAssertEqual(d2?["frameBRefs"] as? Int, 1, "current pick in frame-b must keep its marker")
                                                                    done.fulfill()
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        wait(for: [done], timeout: 15)
    }

    func testDraftBatchesTextAndDOMElementPinInOnePrompt() {
        let draft = BrowserReviewDraft()
        draft.beginComment(selection: BrowserReviewSelection(
            url: "http://127.0.0.1:8765/artifact-preview.html",
            quote: "API contract verified",
            heading: "Phase 3 Summary",
            selector: "ul > li:nth-of-type(1)"
        ))
        XCTAssertTrue(draft.addNote(body: "Add timeout note"))

        draft.beginComment(selection: BrowserReviewSelection(
            url: "http://127.0.0.1:8765/artifact-preview.html",
            quote: "Summary Card",
            heading: "Phase 3",
            selector: "section.panel > h3",
            htmlSnippet: "<h3>Summary Card</h3>",
            styles: ["color": "rgb(255, 0, 0)"],
            cssDiff: "section.panel > h3 {\n  color: rgb(255, 0, 0); /* was: rgb(242, 242, 245) */\n}",
            isElementPin: true
        ))
        // Empty body is allowed when a CSS diff is attached.
        XCTAssertTrue(draft.addNote(body: ""))

        let prompt = BrowserReviewDraft.formatPrompt(entries: draft.notes)
        XCTAssertTrue(prompt.contains("[1] http://127.0.0.1:8765/artifact-preview.html · section \"Phase 3 Summary\" · element `ul > li:nth-of-type(1)`"))
        XCTAssertTrue(prompt.contains("Comment: Add timeout note"))
        XCTAssertTrue(prompt.contains("[2] http://127.0.0.1:8765/artifact-preview.html · section \"Phase 3\" · element `section.panel > h3` [DOM]"))
        XCTAssertTrue(prompt.contains("```html\n<h3>Summary Card</h3>\n```"))
        XCTAssertTrue(prompt.contains("color: rgb(255, 0, 0); /* was: rgb(242, 242, 245) */"))
        XCTAssertTrue(prompt.contains("Comment: Apply the updated CSS styles above."))
    }

    func testCommentModeToggleSuppressesPillButShortcutStillWorks() {
        let pane = BrowserPaneView(url: URL(string: "about:blank")!, paneID: UUID())
        defer { pane.prepareForDisposal() }

        let received = expectation(description: "shortcut comment received while pill mode off")
        var captured: BrowserReviewSelection?
        pane.onRequestCommentForTest = { selection in
            captured = selection
            received.fulfill()
        }

        let html = "<html><body><h1>Docs</h1><p id='p1'>Toggle check text.</p></body></html>"
        pane.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/docs"))

        let deadline = Date().addingTimeInterval(6)
        func runCheck() {
            pane.webView.evaluateJavaScript(
                """
                (() => {
                  const p = document.getElementById('p1');
                  if (!p || typeof window.__kouenSetBrowserCommentEnabled !== 'function') return false;
                  const range = document.createRange();
                  range.selectNodeContents(p);
                  const sel = window.getSelection();
                  sel.removeAllRanges();
                  sel.addRange(range);
                  const disabled = window.__kouenSetBrowserCommentEnabled(false) === false;
                  const pill = document.querySelector('.kouen-browser-comment-pill');
                  const pillHidden = !pill || pill.style.display === 'none';
                  window.__kouenTriggerBrowserComment();
                  return disabled && pillHidden;
                })()
                """
            ) { result, _ in
                if result as? Bool == true {
                    return
                }
                if Date() < deadline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { runCheck() }
                } else {
                    XCTFail("Timed out waiting for comment mode toggle check")
                }
            }
        }
        runCheck()

        wait(for: [received], timeout: 8)
        XCTAssertEqual(captured?.heading, "Docs")
        XCTAssertEqual(captured?.quote, "Toggle check text.")
    }

    func testBrowserPaneTargetResolverUsesOwningPaneNotActiveWorkspace() {
        let ownBrowserID = UUID()
        let ownAgent = PaneSurface(title: "claude", cwd: "/repo/web", label: "WebAgent")
        let otherWSAgent = PaneSurface(title: "codex", cwd: "/repo/web", label: "OtherWSAgent")
        let unrelatedSameWS = PaneSurface(title: "agy", cwd: "/repo/api", label: "OtherProj")

        let ws1Tab = Tab(
            title: "Frontend",
            cwd: "/repo/web",
            rootPane: .branch(
                direction: .horizontal,
                ratio: 0.5,
                first: .leaf(PaneLeaf(surfaceID: ownAgent.id, surfaces: [ownAgent])),
                second: .browser(BrowserLeaf(id: ownBrowserID, url: URL(string: "https://example.com")!))
            ),
            paneAgents: [ownAgent.id.uuidString: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 101, activity: .idle)]
        )
        let unrelatedTab = Tab(
            title: "Backend",
            cwd: "/repo/api",
            rootPane: .leaf(PaneLeaf(surfaceID: unrelatedSameWS.id, surfaces: [unrelatedSameWS])),
            paneAgents: [unrelatedSameWS.id.uuidString: AgentSnapshot(kind: .antigravity, executable: "agy", pid: 102, activity: .idle)]
        )
        let ws2Tab = Tab(
            title: "ActiveOtherWS",
            cwd: "/repo/web",
            rootPane: .leaf(PaneLeaf(surfaceID: otherWSAgent.id, surfaces: [otherWSAgent])),
            paneAgents: [otherWSAgent.id.uuidString: AgentSnapshot(kind: .codex, executable: "codex", pid: 201, activity: .idle)]
        )

        let ws1 = Workspace(
            name: "WS1",
            sessions: [
                SessionGroup(name: "FE", tabs: [ws1Tab], activeTabID: ws1Tab.id),
                SessionGroup(name: "BE", tabs: [unrelatedTab], activeTabID: unrelatedTab.id),
            ]
        )
        let ws2 = Workspace(name: "WS2", sessions: [SessionGroup(name: "Other", tabs: [ws2Tab], activeTabID: ws2Tab.id)])
        // Active workspace deliberately points at WS2 while the browser pane belongs to WS1.
        let snapshot = SessionSnapshot(workspaces: [ws1, ws2], activeWorkspaceID: ws2.id)

        let targets = DocumentReviewTargetResolver.targets(
            in: snapshot,
            owner: .browserPane(ownBrowserID),
            repoRootResolver: { $0 }
        )
        XCTAssertEqual(targets.map(\.id), [ownAgent.id])
        XCTAssertTrue(targets[0].title.hasPrefix("This Tab · WebAgent"))

        let missing = DocumentReviewTargetResolver.targets(
            in: snapshot,
            owner: .browserPane(UUID()),
            repoRootResolver: { $0 }
        )
        XCTAssertTrue(missing.isEmpty)
    }
}
