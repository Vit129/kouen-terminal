import Foundation
import KouenCore
import KouenIPC
import KouenSettings

/// GUI-side coordinator that replaces `AIProviderAwakeService`:
/// - runs one-time legacy `UserDefaults` migration into `settings.json`
/// - enforces `D2`: external AI GUI apps hold idle-sleep only by default; closed-lid hint is opt-in
/// - bridges live OSC 9;4 `SurfaceProgressTracker` transitions to daemon transient hints with keepalive
/// - caches `AwakeStatusSnapshot` from `KouenDaemon` and notifies UI observers off `@MainActor`
@MainActor
public final class AwakeCoordinator {
    public static let shared = AwakeCoordinator()
    public static let externalAISourceKey = "gui-external-ai"
    public static let progressSourceKey = "gui-progress"
    public static let keepaliveIntervalSeconds: TimeInterval = 10

    public private(set) var status = AwakeStatusSnapshot()
    public private(set) var externalClosedLidHintSent = false
    public private(set) var progressHintSent = false

    private let externalMonitor: ExternalAIProviderMonitor
    private let assertions: ActivityAssertionManager
    private let settingsProvider: @MainActor () -> AwakeSettings
    private let daemonRequester: @Sendable (IPCRequest) async -> IPCResponse?
    private let migrateSettings: @MainActor () -> KouenSettings
    private let sleepDisabledReader: @Sendable () -> Bool?
    private let helperStateProvider: @MainActor () async -> ClosedLidHelperState

    private var started = false
    private var pollTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var snapshotObserver: NSObjectProtocol?
    private var activeProgressSurfaces: [SurfaceID] = []
    private var lastExternalClosedLidReasons: [String] = []
    private var lastSnapshotRefreshAt: TimeInterval = 0
    private var lastHelperInstallerState: ClosedLidHelperState?
    private var lastHelperInstallerCheckedAt: TimeInterval = 0
    private var lastDaemonHelperState: ClosedLidHelperState?
    private static let helperInstallerCacheTTL: TimeInterval = 30.0
    private static let snapshotRefreshMinInterval: TimeInterval = 2.0

    init(
        externalMonitor: ExternalAIProviderMonitor = ExternalAIProviderMonitor(),
        assertions: ActivityAssertionManager = .shared,
        settingsProvider: @escaping @MainActor () -> AwakeSettings = { KouenSettings.load().awake },
        daemonRequester: @escaping @Sendable (IPCRequest) async -> IPCResponse? = { req in
            await SessionCoordinator.shared.requestDaemon(req)
        },
        migrateSettings: @escaping @MainActor () -> KouenSettings = {
            AwakeSettingsMigration.migrateIfNeeded()
        },
        sleepDisabledReader: @escaping @Sendable () -> Bool? = {
            IOPMRootDomainReader.isSleepDisabled()
        },
        helperStateProvider: (@MainActor () async -> ClosedLidHelperState)? = nil
    ) {
        self.externalMonitor = externalMonitor
        self.assertions = assertions
        self.settingsProvider = settingsProvider
        self.daemonRequester = daemonRequester
        self.migrateSettings = migrateSettings
        self.sleepDisabledReader = sleepDisabledReader
        self.helperStateProvider = helperStateProvider ?? { await SleepHelperInstaller.shared.refreshState() }
    }

    public func start() {
        guard !started else { return }
        started = true

        _ = migrateSettings()

        externalMonitor.startObserving { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.reconcileExternalAIProviders()
            }
        }

        SurfaceProgressTracker.shared.onBusySurfacesChanged = { [weak self] surfaces in
            Task { @MainActor [weak self] in
                await self?.handleProgressSurfacesChanged(surfaces)
            }
        }
        activeProgressSurfaces = SurfaceProgressTracker.shared.activeSurfaceIDs

        snapshotObserver = NotificationCenter.default.addObserver(
            forName: NotificationBus.shared.snapshotChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let payload = note.userInfo?["payload"] as? SnapshotChangedPayload,
                  !payload.metadataOnly else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = MonotonicClock.nowSeconds()
                guard now - self.lastSnapshotRefreshAt >= Self.snapshotRefreshMinInterval else { return }
                await self.refreshNow()
            }
        }

        pollTask = Task { @MainActor [weak self] in
            await self?.refreshNow()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { return }
                await self.refreshNow()
            }
        }

        keepaliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.keepaliveIntervalSeconds))
                guard !Task.isCancelled, let self else { return }
                await self.sendActiveHintKeepalives()
            }
        }
    }

    public func stop() {
        started = false
        pollTask?.cancel()
        pollTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        if let obs = snapshotObserver {
            NotificationCenter.default.removeObserver(obs)
            snapshotObserver = nil
        }
        externalMonitor.stopObserving()
        SurfaceProgressTracker.shared.onBusySurfacesChanged = nil
        clearExternalIdleAssertion()
    }

    public func refreshNow() async {
        lastSnapshotRefreshAt = MonotonicClock.nowSeconds()
        await reconcileExternalAIProviders()
        await fetchAndPublishStatus()
    }

    public func setManualAwake(_ mode: ManualAwakeMode) async {
        if case let .awakeStatus(snapshot) = await daemonRequester(.setManualAwake(mode)) {
            publishStatus(snapshot)
        } else {
            await fetchAndPublishStatus()
        }
    }

    public func resetStuckSleepDisabled() async {
        if case let .awakeStatus(snapshot) = await daemonRequester(.resetStuckSleepDisabled) {
            publishStatus(snapshot)
        } else {
            await fetchAndPublishStatus()
        }
    }

    public func notifySettingsUpdated() async {
        await reconcileExternalAIProviders()
        if case let .awakeStatus(snapshot) = await daemonRequester(.reloadAwakeSettings) {
            publishStatus(snapshot)
        } else {
            await fetchAndPublishStatus()
        }
    }

    public func updateAwakeSettings(_ mutate: (inout AwakeSettings) -> Void) async {
        var updated = settingsProvider()
        mutate(&updated)
        var full = KouenSettings.load()
        full.awake = updated
        try? full.save()
        SessionCoordinator.shared.settings.awake = updated
        await notifySettingsUpdated()
    }

    /// Evaluates external AI provider apps against D2:
    /// - idle-sleep assertion is held when `keepAwakeForExternalAIApps` is true
    /// - daemon closed-lid transient hint is sent ONLY when `closedLidForExternalAIApps` is ALSO true
    public func reconcileExternalAIProviders() async {
        let settings = settingsProvider()
        let providers = externalMonitor.runningProviders()
        let providerNames = providers.map(\.displayName)
        let shouldHoldIdle = settings.keepAwakeForExternalAIApps && !providers.isEmpty

        if shouldHoldIdle {
            assertions.beginActivity(
                key: "\(ExternalAIProviderMonitor.assertionKeyPrefix)active",
                surfaceID: nil,
                reason: "External AI apps (\(providerNames.joined(separator: ", ")))",
                options: .idleSystemSleepDisabled
            )
        } else {
            clearExternalIdleAssertion()
        }

        let shouldHoldClosedLid = shouldHoldIdle && settings.closedLidForExternalAIApps
        if shouldHoldClosedLid {
            let reasons = providerNames.map { "External AI: \($0)" }
            if !externalClosedLidHintSent || lastExternalClosedLidReasons != reasons {
                externalClosedLidHintSent = true
                lastExternalClosedLidReasons = reasons
                _ = await daemonRequester(
                    .setTransientActivityHint(source: Self.externalAISourceKey, active: true, reasons: reasons)
                )
            }
        } else if externalClosedLidHintSent {
            externalClosedLidHintSent = false
            lastExternalClosedLidReasons = []
            _ = await daemonRequester(
                .setTransientActivityHint(source: Self.externalAISourceKey, active: false, reasons: [])
            )
        }
    }

    public func handleProgressSurfacesChanged(_ surfaces: [SurfaceID]) async {
        activeProgressSurfaces = surfaces
        if !surfaces.isEmpty {
            progressHintSent = true
            let reasons = surfaces.map { "OSC 9;4 progress (\($0.uuidString.prefix(8)))" }
            _ = await daemonRequester(
                .setTransientActivityHint(source: Self.progressSourceKey, active: true, reasons: reasons)
            )
        } else if progressHintSent {
            progressHintSent = false
            _ = await daemonRequester(
                .setTransientActivityHint(source: Self.progressSourceKey, active: false, reasons: [])
            )
        }
    }

    // MARK: - Helpers

    private func sendActiveHintKeepalives() async {
        if !activeProgressSurfaces.isEmpty {
            let reasons = activeProgressSurfaces.map { "OSC 9;4 progress (\($0.uuidString.prefix(8)))" }
            progressHintSent = true
            _ = await daemonRequester(
                .setTransientActivityHint(source: Self.progressSourceKey, active: true, reasons: reasons)
            )
        }
        let settings = settingsProvider()
        let providers = externalMonitor.runningProviders()
        if settings.keepAwakeForExternalAIApps, settings.closedLidForExternalAIApps, !providers.isEmpty {
            let reasons = providers.map { "External AI: \($0.displayName)" }
            externalClosedLidHintSent = true
            _ = await daemonRequester(
                .setTransientActivityHint(source: Self.externalAISourceKey, active: true, reasons: reasons)
            )
        }
    }

    private func cachedHelperInstallerState(daemonHelperState: ClosedLidHelperState?) async -> ClosedLidHelperState {
        let now = MonotonicClock.nowSeconds()
        let daemonStateChanged = daemonHelperState != lastDaemonHelperState
        if !daemonStateChanged,
           let cached = lastHelperInstallerState,
           cached != .requiresApproval,
           now - lastHelperInstallerCheckedAt < Self.helperInstallerCacheTTL {
            return cached
        }
        let fresh = await helperStateProvider()
        lastHelperInstallerState = fresh
        lastHelperInstallerCheckedAt = now
        lastDaemonHelperState = daemonHelperState
        return fresh
    }

    private func fetchAndPublishStatus() async {
        if case let .awakeStatus(snapshot) = await daemonRequester(.getAwakeStatus) {
            let installerState = await cachedHelperInstallerState(daemonHelperState: snapshot.helperState)
            publishStatus(Self.mergingInstallerState(snapshot, installerState: installerState))
            return
        }
        let reader = sleepDisabledReader
        let kernelDisabled = await Task.detached(priority: .utility) { reader() }.value
        let helperState = await cachedHelperInstallerState(daemonHelperState: nil)
        let fallbackSnapshot = AwakeStatusSnapshot(
            idleSleepHeld: assertions.activeAssertionCount > 0,
            closedLidLeaseHeld: false,
            kernelSleepDisabled: kernelDisabled,
            hasKernelDrift: kernelDisabled == true,
            activeReasons: assertions.activeAssertionCount > 0 ? ["GUI activity"] : [],
            manualMode: .off,
            manualRemainingSeconds: nil,
            pauseReasons: helperState == .requiresApproval ? [.helperRequiresApproval] : [],
            helperState: helperState
        )
        publishStatus(fallbackSnapshot)
    }

    static func mergingInstallerState(
        _ snapshot: AwakeStatusSnapshot,
        installerState: ClosedLidHelperState
    ) -> AwakeStatusSnapshot {
        // KouenDaemon cannot query SMAppService.daemon BTM status directly; when SMAppService
        // reports .requiresApproval while the socket is absent, preserve .requiresApproval for UI.
        guard snapshot.helperState != .ready,
              installerState == .requiresApproval,
              snapshot.helperState == .notInstalled else {
            return snapshot
        }
        var pauses = snapshot.pauseReasons.filter { $0 != .helperNotInstalled }
        if !pauses.contains(.helperRequiresApproval) {
            pauses.append(.helperRequiresApproval)
        }
        return AwakeStatusSnapshot(
            idleSleepHeld: snapshot.idleSleepHeld,
            closedLidLeaseHeld: snapshot.closedLidLeaseHeld,
            kernelSleepDisabled: snapshot.kernelSleepDisabled,
            hasKernelDrift: snapshot.hasKernelDrift,
            activeReasons: snapshot.activeReasons,
            manualMode: snapshot.manualMode,
            manualRemainingSeconds: snapshot.manualRemainingSeconds,
            pauseReasons: pauses.sorted { $0.rawValue < $1.rawValue },
            helperState: .requiresApproval,
            thermalStateLabel: snapshot.thermalStateLabel,
            batteryPercent: snapshot.batteryPercent,
            isOnAC: snapshot.isOnAC,
            activeLeases: snapshot.activeLeases
        )
    }

    private func clearExternalIdleAssertion() {
        assertions.endActivity(key: "\(ExternalAIProviderMonitor.assertionKeyPrefix)active")
    }

    private func publishStatus(_ snapshot: AwakeStatusSnapshot) {
        let changed = snapshot != status
        status = snapshot
        if changed {
            NotificationCenter.default.post(
                name: NotificationBus.shared.awakeStatusChanged,
                object: snapshot
            )
        }
    }
}
