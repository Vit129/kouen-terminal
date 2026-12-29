import AppKit
import XCTest
@testable import KouenApp

/// The sidebar's buttons are centred in a row of `tabBarHeight`; the title beside them must be too.
@MainActor
final class TopRowHeightTests: XCTestCase {
    func testTitleRowIsAsHighAsTheSidebarsRowUnderATransparentTitlebar() {
        for sessionFirst in [true, false] {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            defer { window.close() }
            let content = NSView()
            window.contentView = content
            let bar = TerminalTabBarView(sessionFirst: sessionFirst)
            bar.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.topAnchor.constraint(equalTo: content.topAnchor),
                bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            ])
            content.layoutSubtreeIfNeeded()
            XCTAssertEqual(bar.frame.height, KouenDesign.tabBarHeight, "session-first: \(sessionFirst)")
        }
    }
}
