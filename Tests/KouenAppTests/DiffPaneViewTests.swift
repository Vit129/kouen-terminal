import XCTest
import AppKit
import SwiftUI
import KouenIPC
@testable import KouenApp

/// Regression tests for DiffPaneView refreshing when `diffText` changes on a rootView swap
/// and checking the daemon response before clearing annotation text.
@MainActor
final class DiffPaneViewTests: XCTestCase {
    private func findTextView(in root: NSView) -> NSTextView? {
        if let tv = root as? NSTextView { return tv }
        for subview in root.subviews {
            if let found = findTextView(in: subview) { return found }
        }
        return nil
    }

    func testRootViewSwapRefreshesDisplayedDiff() {
        let diff1 = """
        diff --git a/a.swift b/a.swift
        --- a/a.swift
        +++ a/a.swift
        @@ -1 +1 @@
        -let a = 1
        +let a = 2
        """
        let diff2 = """
        diff --git a/b.swift b/b.swift
        --- a/b.swift
        +++ b/b.swift
        @@ -1 +1 @@
        -let b = 10
        +let b = 20
        """

        let hosting = NSHostingView(rootView: DiffPaneView(diffText: diff1, title: "1"))
        hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        hosting.rootView = DiffPaneView(diffText: diff2, title: "2")
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let tv = findTextView(in: hosting)
        XCTAssertEqual(tv?.string, diff2, "swapping rootView with a new diffText must refresh the rendered diff")

        // Swapping to empty diff clears old text.
        hosting.rootView = DiffPaneView(diffText: "", title: "Empty")
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(findTextView(in: hosting)?.string, "")
    }

    func testAnnotationOutcomeChecksDaemonResponse() {
        let okOutcome = DiffPaneView.annotationOutcome(for: .ok)
        XCTAssertTrue(okOutcome.shouldClearAndDismiss)
        XCTAssertEqual(okOutcome.toastMessage, "✓ Sent feedback to active agent")

        let rejected = DiffPaneView.annotationOutcome(for: .error("write refused"))
        XCTAssertFalse(rejected.shouldClearAndDismiss, "rejected write must keep annotation text open")
        XCTAssertEqual(rejected.toastMessage, "Failed to send feedback to active agent")

        let disconnected = DiffPaneView.annotationOutcome(for: nil)
        XCTAssertFalse(disconnected.shouldClearAndDismiss, "nil response must keep annotation text open")
        XCTAssertEqual(disconnected.toastMessage, "Failed to send feedback to active agent")
    }
}
