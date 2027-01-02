import AppKit
import XCTest
@testable import KouenApp
@testable import KouenCore

@MainActor
final class SidePanelShortcutTests: XCTestCase {
    func testCommandShiftBackslashTogglesTheSidePanelOnly() {
        _ = NSApplication.shared // The menu points at the app's delegate.
        let items = MainMenuBuilder.build().items.compactMap(\.submenu).flatMap(\.items)
        let bound = items.filter {
            $0.keyEquivalent == "\\" && $0.keyEquivalentModifierMask == [.command, .shift]
        }
        XCTAssertEqual(bound.map(\.title), ["Show or Hide Side Panel"])
        XCTAssertEqual(bound.first?.action, NSSelectorFromString("toggleSidePanel"))
        XCTAssertTrue(bound.first?.target?.responds(to: NSSelectorFromString("toggleSidePanel")) ?? false)
        XCTAssertFalse(items.contains { $0.title == "Tab Overview" })
    }
}
