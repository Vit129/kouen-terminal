import XCTest
@testable import KouenApp
import KouenCore
import KouenIPC
import KouenSettings

private final class RecordedDaemonRequests: @unchecked Sendable {
    private let lock = NSLock()
    var requests: [IPCRequest] = []

    func append(_ req: IPCRequest) {
        lock.lock()
        requests.append(req)
        lock.unlock()
    }

    func clear() {
        lock.lock()
        requests.removeAll()
        lock.unlock()
    }
}

@MainActor
final class AwakeCoordinatorTests: XCTestCase {
    func testExternalAIProviderMatching() {
        XCTAssertTrue(ExternalAIProviderMonitor.isProvider(bundleID: "com.microsoft.VSCode", name: nil))
        XCTAssertTrue(ExternalAIProviderMonitor.isProvider(bundleID: nil, name: "Antigravity"))
        XCTAssertTrue(ExternalAIProviderMonitor.isProvider(bundleID: "x.y", name: "ChatGPT"))
        XCTAssertFalse(ExternalAIProviderMonitor.isProvider(bundleID: "com.apple.finder", name: "Finder"))
        XCTAssertTrue(ExternalAIProviderMonitor.isProvider(bundleID: "com.openmausbot.app", name: "OpenMausBot"))
        // A macOS service whose name merely contains a provider's name.
        XCTAssertFalse(ExternalAIProviderMonitor.isProvider(bundleID: "com.apple.TextInputUI.xpc.CursorUIViewService", name: "CursorUIViewService"))
    }

    func test_TS_2515_FE_IT_externalAIGuiAppsDefaultIdleOnlyAndOptInClosedLid() async {
        let recorded = RecordedDaemonRequests()
        var currentSettings = AwakeSettings() // Default: keepAwakeForExternalAIApps = true, closedLidForExternalAIApps = false
        var apps = [
            DetectedExternalAIApp(displayName: "Claude", bundleIdentifier: "com.anthropic.claudefordesktop", processIdentifier: 901),
            DetectedExternalAIApp(displayName: "Finder", bundleIdentifier: "com.apple.finder", processIdentifier: 902),
        ]

        let assertions = ActivityAssertionManager()
        let monitor = ExternalAIProviderMonitor(runningAppsProvider: { apps })
        let coordinator = AwakeCoordinator(
            externalMonitor: monitor,
            assertions: assertions,
            settingsProvider: { currentSettings },
            daemonRequester: { req in
                recorded.append(req)
                return .ok
            },
            migrateSettings: { KouenSettings() },
            sleepDisabledReader: { false }
        )

        // 1. Default policy (D2): hold local idle-sleep assertion, NEVER send closed-lid hint to daemon
        await coordinator.reconcileExternalAIProviders()
        XCTAssertTrue(assertions.isAsserted(key: "\(ExternalAIProviderMonitor.assertionKeyPrefix)active"))
        XCTAssertFalse(coordinator.externalClosedLidHintSent)
        XCTAssertTrue(recorded.requests.isEmpty, "Default external AI awake must hold idle-sleep only, without closed-lid daemon hint")

        // 2. Opt-in closedLidForExternalAIApps: now send transient hint for daemon closed-lid lease
        currentSettings.closedLidForExternalAIApps = true
        await coordinator.reconcileExternalAIProviders()
        XCTAssertTrue(coordinator.externalClosedLidHintSent)
        XCTAssertEqual(recorded.requests.count, 1)
        if case let .setTransientActivityHint(source, active, reasons) = recorded.requests.first {
            XCTAssertEqual(source, AwakeCoordinator.externalAISourceKey)
            XCTAssertTrue(active)
            XCTAssertEqual(reasons, ["External AI: Claude"])
        } else {
            XCTFail("Expected active external AI transient hint")
        }

        // 3. When external AI quits -> release idle assertion and clear daemon transient hint idempotently
        apps.removeAll()
        recorded.clear()
        await coordinator.reconcileExternalAIProviders()
        XCTAssertFalse(assertions.isAsserted(key: "\(ExternalAIProviderMonitor.assertionKeyPrefix)active"))
        XCTAssertFalse(coordinator.externalClosedLidHintSent)
        XCTAssertEqual(recorded.requests.count, 1)
        if case let .setTransientActivityHint(source, active, _) = recorded.requests.first {
            XCTAssertEqual(source, AwakeCoordinator.externalAISourceKey)
            XCTAssertFalse(active)
        } else {
            XCTFail("Expected deactivation external AI transient hint")
        }

        // Subsequent reconcile while still disabled does not spam daemon
        await coordinator.reconcileExternalAIProviders()
        XCTAssertEqual(recorded.requests.count, 1)

        // Daemon .notInstalled must not overwrite GUI SMAppService .requiresApproval
        let daemonSnap = AwakeStatusSnapshot(
            idleSleepHeld: true,
            pauseReasons: [.helperNotInstalled],
            helperState: .notInstalled
        )
        let merged = AwakeCoordinator.mergingInstallerState(daemonSnap, installerState: .requiresApproval)
        XCTAssertEqual(merged.helperState, .requiresApproval)
        XCTAssertTrue(merged.pauseReasons.contains(.helperRequiresApproval))
        XCTAssertFalse(merged.pauseReasons.contains(.helperNotInstalled))
    }
}
