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

    func testReconcileDeduplicatesUnchangedExternalHintAndCachesHelperState() async {
        let recorded = RecordedDaemonRequests()
        var currentSettings = AwakeSettings()
        currentSettings.closedLidForExternalAIApps = true
        let apps = [
            DetectedExternalAIApp(displayName: "Claude", bundleIdentifier: "com.anthropic.claudefordesktop", processIdentifier: 901),
        ]
        var helperChecks = 0
        let monitor = ExternalAIProviderMonitor(runningAppsProvider: { apps })
        let coordinator = AwakeCoordinator(
            externalMonitor: monitor,
            assertions: ActivityAssertionManager(),
            settingsProvider: { currentSettings },
            daemonRequester: { req in
                recorded.append(req)
                if case .getAwakeStatus = req {
                    return .awakeStatus(AwakeStatusSnapshot(helperState: .ready))
                }
                return .ok
            },
            migrateSettings: { KouenSettings() },
            sleepDisabledReader: { false },
            helperStateProvider: {
                helperChecks += 1
                return .ready
            }
        )

        await coordinator.reconcileExternalAIProviders()
        await coordinator.reconcileExternalAIProviders()
        let hintCount = recorded.requests.filter {
            if case .setTransientActivityHint = $0 { return true }
            return false
        }.count
        XCTAssertEqual(hintCount, 1, "repeated reconcile with unchanged apps must not spam transient hints")

        await coordinator.refreshNow()
        await coordinator.refreshNow()
        XCTAssertEqual(helperChecks, 1, "ready helper installer state must be cached within TTL")
    }

    func testOnlyFullTypedSnapshotsTriggerARefresh() async {
        let recorded = RecordedDaemonRequests()
        let coordinator = AwakeCoordinator(
            externalMonitor: ExternalAIProviderMonitor(runningAppsProvider: { [] }),
            assertions: ActivityAssertionManager(),
            settingsProvider: { AwakeSettings() },
            daemonRequester: { req in
                recorded.append(req)
                return .awakeStatus(AwakeStatusSnapshot(helperState: .ready))
            },
            migrateSettings: { KouenSettings() },
            sleepDisabledReader: { false },
            helperStateProvider: { .ready }
        )
        func post(_ userInfo: [String: Any]) {
            NotificationCenter.default.post(
                name: NotificationBus.shared.snapshotChanged, object: nil, userInfo: userInfo
            )
        }
        func payload(metadataOnly: Bool) -> SnapshotChangedPayload {
            SnapshotChangedPayload(revision: 1, structureChanged: false, metadataOnly: metadataOnly, chromeChanged: true)
        }

        coordinator.start()
        defer { coordinator.stop() }
        // Outlast the refresh that start() runs and the 2 s snapshot throttle; the 5 s poll is still ahead.
        try? await Task.sleep(for: .milliseconds(2_200))
        recorded.clear()

        post(["payload": payload(metadataOnly: true)])
        post(["revision": 2])
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(recorded.requests.count, 0, "color ticks and revision pings must not query the daemon")

        post(["payload": payload(metadataOnly: false)])
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThan(recorded.requests.count, 0, "a full snapshot must refresh the awake status")
    }
}
