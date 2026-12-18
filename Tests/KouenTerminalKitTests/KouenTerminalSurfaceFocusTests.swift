import AppKit
import XCTest
@testable import KouenTerminalKit

final class KouenTerminalSurfaceFocusTests: XCTestCase {
    /// Clearing a pane's `.waiting` notification on focus hangs off `onBecameFocused`. It must
    /// fire when the surface becomes *effectively* focused — first responder × key window, the
    /// AppKit path a click-into / ⌘-Tab-back takes (not just the programmatic `focusTerminal()`
    /// used by tab switches) — and fire exactly once per transition (the `lastReportedFocus`
    /// guard), so the downstream daemon round-trip never fires on a no-op re-focus.
    @MainActor
    func testOnBecameFocusedFiresOncePerFocusInTransition() {
        let view = KouenTerminalSurfaceView(offMainParserFramePipeline: true)
        var fires = 0
        view.onBecameFocused = { fires += 1 }

        // First responder alone, window not key → not effectively focused → no fire.
        _ = view.becomeFirstResponder()
        XCTAssertEqual(fires, 0, "first responder without a key window is not focus-in")

        // Window becomes key while first responder → effectively focused → fires once.
        view.testingSetWindowIsKey(true)
        XCTAssertEqual(fires, 1, "becoming effectively focused fires onBecameFocused")

        // Re-asserting the same state must not re-fire (lastReportedFocus guard).
        view.testingSetWindowIsKey(true)
        _ = view.becomeFirstResponder()
        XCTAssertEqual(fires, 1, "no transition → no extra fire")

        // Lose key (focus-out) then regain it (a second focus-in) → fires again, still once.
        view.testingSetWindowIsKey(false)
        XCTAssertEqual(fires, 1, "focus-out does not fire onBecameFocused")
        view.testingSetWindowIsKey(true)
        XCTAssertEqual(fires, 2, "the next focus-in fires again")
    }

    /// Clicking an unfocused split pane when the Kouen window is inactive must deliver
    /// `mouseDown` on the first click so `makeFirstResponder` moves focus to the clicked
    /// pane instead of leaving keyboard focus on the previous (left) pane.
    @MainActor
    func testAcceptsFirstMouseIsEnabledForSplitClickFocus() {
        let view = KouenTerminalSurfaceView(offMainParserFramePipeline: true)
        XCTAssertTrue(view.acceptsFirstMouse(for: nil))
    }

    /// During a split-container rebuild, `addSubview(container)` attaches every pane to the
    /// window in tree order. `viewDidMoveToWindow()` must not unilaterally claim
    /// `firstResponder`, or it fires `onBecameFocused` for each pane and clobbers the active
    /// pane before `ensureActivePane` restores it.
    @MainActor
    func testViewDidMoveToWindowDoesNotStealFirstResponder() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil }
        let container = NSView(frame: window.contentView!.bounds)
        let left = KouenTerminalSurfaceView(offMainParserFramePipeline: true)
        let right = KouenTerminalSurfaceView(offMainParserFramePipeline: true)
        var focusedPanes: [String] = []
        left.onBecameFocused = { focusedPanes.append("left") }
        right.onBecameFocused = { focusedPanes.append("right") }
        container.addSubview(left)
        container.addSubview(right)

        window.makeFirstResponder(nil)
        window.contentView?.addSubview(container)

        XCTAssertFalse(window.firstResponder === left)
        XCTAssertFalse(window.firstResponder === right)
        XCTAssertEqual(focusedPanes, [])
    }
}
