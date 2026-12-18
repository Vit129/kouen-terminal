import AppKit
import XCTest
import KouenCore
import KouenIPC
import KouenSettings
@testable import KouenApp

final class MenuBarControllerTests: XCTestCase {
    @MainActor
    func test_TS_2402_FE_IT_menuBarIconStartsHiddenWhenDisabled() {
        let controller = MenuBarController(visibilityProvider: { false })
        defer { NSStatusBar.system.removeStatusItem(controller.statusItem) }
        XCTAssertFalse(controller.statusItem.isVisible)
        XCTAssertNotNil(controller.statusItem.menu)
    }

    @MainActor
    func test_TS_2403_FE_IT_settingsChangesHideAndRestoreTheSameMenu() {
        var visible = true
        let controller = MenuBarController(visibilityProvider: { visible })
        defer { NSStatusBar.system.removeStatusItem(controller.statusItem) }
        let menu = controller.statusItem.menu
        XCTAssertTrue(controller.statusItem.isVisible)
        for value in [false, true, false, true] {
            visible = value
            NotificationCenter.default.post(name: NotificationBus.shared.snapshotChanged, object: nil)
            XCTAssertEqual(controller.statusItem.isVisible, value)
            XCTAssertTrue(controller.statusItem.menu === menu)
        }
    }

    @MainActor
    func test_TS_2517_FE_IT_menuBarKeepAwakeStatesAndAccessibilityIDs() throws {
        var status = AwakeStatusSnapshot(
            idleSleepHeld: false,
            closedLidLeaseHeld: false,
            kernelSleepDisabled: false,
            hasKernelDrift: false,
            helperState: .notInstalled
        )
        var settings = AwakeSettings()
        let controller = MenuBarController(
            visibilityProvider: { true },
            awakeStatusProvider: { status },
            awakeSettingsProvider: { settings }
        )
        defer { NSStatusBar.system.removeStatusItem(controller.statusItem) }

        let menu = try XCTUnwrap(controller.statusItem.menu)
        XCTAssertEqual(controller.statusItem.button?.accessibilityIdentifier(), "btn_statusItem_menuBar")

        // State 1: notInstalled -> shows 1-click Enable item + Duration submenu + Settings item
        controller.rebuildMenuForTesting()
        let ids1 = Set(menu.items.compactMap { $0.identifier?.rawValue })
        XCTAssertTrue(ids1.contains("lbl_awakeStatus_menuBar"))
        XCTAssertTrue(ids1.contains("chk_manualAwake_menuBar"))
        XCTAssertTrue(ids1.contains("mnu_awakeDuration_menuBar"))
        XCTAssertTrue(ids1.contains("btn_enableClosedLidHelper_menuBar"))
        XCTAssertTrue(ids1.contains("chk_autoAwakeActiveWork_menuBar"))
        XCTAssertTrue(ids1.contains("btn_openAwakeSettings_menuBar"))
        let durationSub = try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == "mnu_awakeDuration_menuBar" }?.submenu)
        let durIDs = Set(durationSub.items.compactMap { $0.identifier?.rawValue })
        XCTAssertEqual(durIDs, [
            "btn_awakeDuration15m_menuBar",
            "btn_awakeDuration30m_menuBar",
            "btn_awakeDuration1h_menuBar",
            "btn_awakeDuration2h_menuBar",
            "btn_awakeDuration4h_menuBar",
            "btn_awakeDurationIndefinite_menuBar",
            "btn_awakeDurationUntilDone_menuBar",
        ])

        // State 2: requiresApproval -> swaps Enable item for Approve item
        status = AwakeStatusSnapshot(helperState: .requiresApproval)
        controller.rebuildMenuForTesting()
        let ids2 = Set(menu.items.compactMap { $0.identifier?.rawValue })
        XCTAssertTrue(ids2.contains("btn_approveClosedLidHelper_menuBar"))
        XCTAssertFalse(ids2.contains("btn_enableClosedLidHelper_menuBar"))

        // State 3: ready + active + paused/drift -> shows toggle, active reasons, warning & emergency reset
        status = AwakeStatusSnapshot(
            idleSleepHeld: true,
            closedLidLeaseHeld: false,
            kernelSleepDisabled: true,
            hasKernelDrift: true,
            activeReasons: ["Claude Code working"],
            manualMode: .forDuration(seconds: 1800),
            pauseReasons: [.thermalSerious],
            helperState: .ready,
            thermalStateLabel: "Serious"
        )
        settings.closedLidEnabled = true
        controller.rebuildMenuForTesting()
        let ids3 = Set(menu.items.compactMap { $0.identifier?.rawValue })
        XCTAssertTrue(ids3.contains("chk_closedLidAwake_menuBar"))
        XCTAssertTrue(ids3.contains("lbl_awakeReasons_menuBar"))
        XCTAssertTrue(ids3.contains("lbl_awakeWarning_menuBar"))
        XCTAssertTrue(ids3.contains("btn_resetSleepDisabled_menuBar"))
        XCTAssertEqual(menu.items.first { $0.identifier?.rawValue == "chk_closedLidAwake_menuBar" }?.state, .on)
        XCTAssertEqual(menu.items.first { $0.identifier?.rawValue == "chk_manualAwake_menuBar" }?.state, .on)
    }
}
