import AppKit
import KouenCore
import XCTest
@testable import KouenTerminalKit

final class TerminalHostViewTests: XCTestCase {
    @MainActor
    func testTerminalOverlayIndicatorsUseQuietMacPaneRadius() {
        XCTAssertEqual(TerminalHostView.terminalOverlayCornerRadius, 10)
    }

    @MainActor
    func testNewSinglePaneTakesKeyboardFocusInKeyWindow() {
        let endpoint = Endpoint.unix(
            path: FileManager.default.temporaryDirectory
                .appendingPathComponent("kouen-thv-single-\(UUID().uuidString.prefix(8)).sock")
                .path
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.makeKey()
        defer { window.contentView = nil }

        let host = TerminalHostView(surfaceID: UUID(), workingDirectory: "/tmp", endpoint: endpoint)
        defer { host.stopOutputForRetire() }
        window.contentView?.addSubview(host)

        XCTAssertTrue(window.firstResponder === host.surfaceView,
                      "A newly added single pane must still take keyboard focus")
    }

    @MainActor
    func testAddingSecondPaneDoesNotStealFocusFromExistingFocusedPane() {
        let endpoint = Endpoint.unix(
            path: FileManager.default.temporaryDirectory
                .appendingPathComponent("kouen-thv-split-\(UUID().uuidString.prefix(8)).sock")
                .path
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.makeKey()
        defer { window.contentView = nil }

        let first = TerminalHostView(surfaceID: UUID(), workingDirectory: "/tmp", endpoint: endpoint)
        let second = TerminalHostView(surfaceID: UUID(), workingDirectory: "/tmp", endpoint: endpoint)
        defer {
            first.stopOutputForRetire()
            second.stopOutputForRetire()
        }

        window.contentView?.addSubview(first)
        XCTAssertTrue(window.firstResponder === first.surfaceView)

        // Adding a second pane while first is already the key window's focused terminal must not steal focus.
        window.contentView?.addSubview(second)
        XCTAssertTrue(window.firstResponder === first.surfaceView,
                      "Adding/reattaching a second pane must not steal keyboard focus from the focused first pane")
    }

    @MainActor
    func testSplitRebuildPreservesFirstPaneFocusInKeyWindow() {
        let endpoint = Endpoint.unix(
            path: FileManager.default.temporaryDirectory
                .appendingPathComponent("kouen-thv-rebuild-\(UUID().uuidString.prefix(8)).sock")
                .path
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.makeKey()
        defer { window.contentView = nil }

        let first = TerminalHostView(surfaceID: UUID(), workingDirectory: "/tmp", endpoint: endpoint)
        let second = TerminalHostView(surfaceID: UUID(), workingDirectory: "/tmp", endpoint: endpoint)
        defer {
            first.stopOutputForRetire()
            second.stopOutputForRetire()
        }

        // Initial attach, then focus first pane explicitly.
        let container1 = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        container1.addSubview(first)
        container1.addSubview(second)
        window.contentView = container1
        window.makeFirstResponder(first.surfaceView)
        XCTAssertTrue(window.firstResponder === first.surfaceView)

        // Simulate split container rebuild (detach both, reattach in order first then second).
        first.removeFromSuperview()
        second.removeFromSuperview()
        let container2 = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        window.contentView = container2
        container2.addSubview(first)
        container2.addSubview(second)

        XCTAssertTrue(window.firstResponder === first.surfaceView,
                      "Rebuilding a split container must not move focus to the last pane")
    }
}
