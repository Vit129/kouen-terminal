import Foundation
import KouenIPC
import XCTest
@testable import KouenApp

final class TeleportCloudSessionTests: XCTestCase {
    func testTeleportCommandIsInteractivePicker() {
        XCTAssertEqual(AgentLaunchCommands.claudeTeleportPicker, "claude --teleport")
    }

    func testTeleportDirectoryKeepsExistingActiveDirectory() {
        let dir = FileManager.default.temporaryDirectory.path
        XCTAssertEqual(KouenSidebarPanelViewController.teleportDirectory(activeCWD: dir), dir)
    }

    func testTeleportDirectoryFallsBackToHomeForMissingOrEmptyPath() {
        XCTAssertEqual(KouenSidebarPanelViewController.teleportDirectory(activeCWD: ""), NSHomeDirectory())
        XCTAssertEqual(
            KouenSidebarPanelViewController.teleportDirectory(activeCWD: "/nonexistent/\(UUID().uuidString)"),
            NSHomeDirectory()
        )
    }
}
