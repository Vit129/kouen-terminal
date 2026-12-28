import AppKit
import Foundation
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
        XCTAssertEqual(captured?.heading, "Artifact Section")
        XCTAssertEqual(captured?.selector, "#target")
        XCTAssertEqual(captured?.quote, "Nested artifact quote.")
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
}
