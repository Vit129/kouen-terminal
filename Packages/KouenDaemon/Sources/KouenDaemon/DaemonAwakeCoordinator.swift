#if os(macOS)
import Darwin
import Foundation
import IOKit.pwr_mgt
#else
import Foundation
#endif
import KouenCore
import KouenIPC
import KouenSettings

public protocol DaemonIdleAssertionHolding: Sendable {
    func setHeld(_ held: Bool, reason: String)
}

public final class SystemIdleAssertionHolder: DaemonIdleAssertionHolding, @unchecked Sendable {
    private let lock = NSLock()
    #if os(macOS)
    private var assertionID: IOPMAssertionID = 0
    #endif
    private var isHeld = false

    public init() {}

    public func setHeld(_ held: Bool, reason: String) {
        lock.lock()
        defer { lock.unlock() }
        guard held != isHeld else { return }
        #if os(macOS)
        if held {
            var id: IOPMAssertionID = 0
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason as CFString,
                &id
            )
            if status == kIOReturnSuccess {
                assertionID = id
                isHeld = true
            }
        } else {
            if assertionID != 0 {
                IOPMAssertionRelease(assertionID)
                assertionID = 0
            }
            isHeld = false
        }
        #else
        isHeld = held
        #endif
    }
}

/// Daemon-side coordinator that evaluates active Kouen workloads, manual overrides,
/// and system safety guards independently of GUI `AppIdleThrottle` suspension.
/// @unchecked Sendable: all mutable state is confined to the serial `queue`.
public final class DaemonAwakeCoordinator: @unchecked Sendable {
    public static let leaseID = "daemon-awake"
    public static let defaultLeaseTTLSeconds = 60
    public static let heartbeatIntervalSeconds: TimeInterval = 20
    public static let transientHintTTLSeconds: TimeInterval = 20

    private struct TransientHint {
        let reasons: [String]
        let expiresAt: TimeInterval
    }

    private let queue = DispatchQueue(label: "com.vit129.kouen.daemon.awake")
    private let workSignalsProvider: @Sendable () -> [String]
    private let safetyMonitor: SystemSafetyMonitor
    private let helperClient: any SleepHelperClientProtocol
    private let assertionHolder: any DaemonIdleAssertionHolding
    private let monotonicNow: @Sendable () -> TimeInterval
    private let settingsProvider: @Sendable () -> KouenSettings
    private let kernelSleepReader: @Sendable () -> Bool?
    private let helperInstalledProbe: @Sendable () -> ClosedLidHelperState
    private let helperProbeWithResponse: @Sendable () -> (ClosedLidHelperState, SleepLeaseResponse?)
    private let closedLidSleepExpected: @Sendable () -> Bool
    private let requestSystemSleep: @Sendable () -> Bool
    private let ownerKey: String

    private static let settingsCacheTTLSeconds: TimeInterval = 5.0
    private static let activeHelperProbeIntervalSeconds: TimeInterval = 5.0
    private static let minTimerEvalIntervalSeconds: TimeInterval = 4.0

    private var harnessRuns: [ClaudeCodeHarness.RunSummary] = []
    private var transientHints: [String: TransientHint] = [:]
    private var manualMode: ManualAwakeMode = .off
    private var manualDeadlineMonotonic: TimeInterval?
    private var workDebounceDeadlineMonotonic: TimeInterval?
    private var lastWorkReasons: [String] = []
    private var lastLeaseRenewMonotonic: TimeInterval?
    private var lastEvaluatedMonotonic: TimeInterval?
    private var lastEvaluatedWallTime: TimeInterval?
    private var cachedSettings: KouenSettings?
    private var cachedSettingsAtMonotonic: TimeInterval?
    private var cachedHelperState: ClosedLidHelperState?
    private var lastHelperProbeMonotonic: TimeInterval?
    private var lastHelperResponse: SleepLeaseResponse?
    private var lastIdleNeeded: Bool?
    private var lastWantsClosedLid: Bool?
    private var closedLidLeaseHeld = false
    private var closedLidSleepPending = false
    private var isShuttingDown = false
    private var started = false
    private var safetyObserverID: UUID?
    private var ticker: DispatchSourceTimer?
    private var wakeTicker: DispatchSourceTimer?
    private var latestSnapshot = AwakeStatusSnapshot()

    public init(
        registry: SurfaceRegistry? = nil,
        workSignalsProvider: (@Sendable () -> [String])? = nil,
        safetyMonitor: SystemSafetyMonitor = .shared,
        helperClient: any SleepHelperClientProtocol = SleepHelperClient(),
        assertionHolder: any DaemonIdleAssertionHolding = SystemIdleAssertionHolder(),
        monotonicNow: @escaping @Sendable () -> TimeInterval = { MonotonicClock.nowSeconds() },
        settingsProvider: @escaping @Sendable () -> KouenSettings = { KouenSettings.load() },
        kernelSleepReader: @escaping @Sendable () -> Bool? = { IOPMRootDomainReader.isSleepDisabled() },
        helperInstalledProbe: (@Sendable () -> ClosedLidHelperState)? = nil,
        closedLidSleepExpected: @escaping @Sendable () -> Bool = { IOPMRootDomainReader.isClosedLidSleepExpected() },
        requestSystemSleep: @escaping @Sendable () -> Bool = DaemonAwakeCoordinator.defaultRequestSystemSleep,
        ownerKey: String = "daemon:\(ProcessInfo.processInfo.processIdentifier)"
    ) {
        if let workSignalsProvider {
            self.workSignalsProvider = workSignalsProvider
        } else if let registry {
            self.workSignalsProvider = { registry.activeWorkSignals() }
        } else {
            self.workSignalsProvider = { [] }
        }
        self.safetyMonitor = safetyMonitor
        self.helperClient = helperClient
        self.assertionHolder = assertionHolder
        self.monotonicNow = monotonicNow
        self.settingsProvider = settingsProvider
        self.kernelSleepReader = kernelSleepReader
        if let helperInstalledProbe {
            self.helperInstalledProbe = helperInstalledProbe
            self.helperProbeWithResponse = { (helperInstalledProbe(), nil) }
        } else {
            self.helperInstalledProbe = DaemonAwakeCoordinator.defaultHelperProbe
            self.helperProbeWithResponse = DaemonAwakeCoordinator.defaultHelperProbeWithResponse
        }
        self.closedLidSleepExpected = closedLidSleepExpected
        self.requestSystemSleep = requestSystemSleep
        self.ownerKey = ownerKey
    }

    public func start() {
        queue.sync {
            guard !started else { return }
            started = true
            isShuttingDown = false
        }
        safetyMonitor.startMonitoring()
        let obsID = safetyMonitor.addChangeObserver { [weak self] in
            self?.evaluateWorkNow()
        }
        queue.sync {
            self.safetyObserverID = obsID
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 5, repeating: 5)
            timer.setEventHandler { [weak self] in
                self?.evaluateFromTimerLocked()
            }
            timer.resume()
            self.ticker = timer
            // `ticker` stops counting while the Mac sleeps. A wall-clock timer is already due on
            // wake, so a wake that lasts a few seconds still gets a check. Both are kept because
            // setting the clock back would stall this one.
            let wakeTimer = DispatchSource.makeTimerSource(queue: self.queue)
            wakeTimer.schedule(wallDeadline: .now() + 5, repeating: 5)
            wakeTimer.setEventHandler { [weak self] in
                self?.evaluateFromTimerLocked()
            }
            wakeTimer.resume()
            self.wakeTicker = wakeTimer
            self.evaluateLocked(forceRefresh: true)
        }
    }

    public func stop() {
        let obsID: UUID? = queue.sync {
            guard !isShuttingDown else { return nil }
            isShuttingDown = true
            ticker?.cancel()
            ticker = nil
            wakeTicker?.cancel()
            wakeTicker = nil
            let id = safetyObserverID
            safetyObserverID = nil
            return id
        }
        if let obsID {
            safetyMonitor.removeChangeObserver(obsID)
        }
        assertionHolder.setHeld(false, reason: "Daemon shutdown")
        queue.sync {
            if closedLidLeaseHeld {
                _ = try? helperClient.send(
                    SleepLeaseRequest(action: .releaseAllForOwner, ownerKey: ownerKey),
                    timeout: 1.0
                )
                closedLidLeaseHeld = false
            }
        }
    }

    public func evaluateWorkNow() {
        queue.async { [weak self] in
            self?.evaluateLocked()
        }
    }

    /// Synchronous evaluation variant for deterministic tests.
    public func evaluateWorkSync() {
        queue.sync {
            evaluateLocked()
        }
    }

    public func updateHarnessRuns(_ runs: [ClaudeCodeHarness.RunSummary]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.harnessRuns = runs
            self.evaluateLocked()
        }
    }

    public func setTransientHint(
        source: String,
        active: Bool,
        reasons: [String],
        ttlSeconds: TimeInterval = DaemonAwakeCoordinator.transientHintTTLSeconds
    ) {
        queue.sync {
            let now = monotonicNow()
            if active {
                let normalizedReasons = reasons.isEmpty ? ["Terminal activity"] : reasons
                let newExpiry = now + max(1, ttlSeconds)
                let unchanged = transientHints[source]?.reasons == normalizedReasons
                transientHints[source] = TransientHint(
                    reasons: normalizedReasons,
                    expiresAt: newExpiry
                )
                // Keepalive hints with unchanged reasons only extend TTL; avoid re-probing
                // disk settings and the privileged sleep helper on every heartbeat.
                if unchanged,
                   let lastEval = lastEvaluatedMonotonic,
                   now - lastEval < Self.heartbeatIntervalSeconds {
                    return
                }
            } else {
                guard transientHints.removeValue(forKey: source) != nil else { return }
            }
            evaluateLocked()
        }
    }

    public func clearTransientHints(forSourcePrefix prefix: String) {
        queue.sync {
            let before = transientHints.count
            transientHints = transientHints.filter { !$0.key.hasPrefix(prefix) }
            guard transientHints.count != before else { return }
            evaluateLocked()
        }
    }

    @discardableResult
    public func setManualAwake(_ mode: ManualAwakeMode) -> AwakeStatusSnapshot {
        queue.sync {
            manualMode = mode
            let now = monotonicNow()
            switch mode {
            case let .forDuration(seconds) where seconds > 0:
                manualDeadlineMonotonic = now + TimeInterval(seconds)
            case .forDuration:
                manualMode = .off
                manualDeadlineMonotonic = nil
            case .off, .indefinitely, .untilActiveWorkFinishes:
                manualDeadlineMonotonic = nil
            }
            evaluateLocked(forceRefresh: true)
            return latestSnapshot
        }
    }

    @discardableResult
    public func reloadSettings() -> AwakeStatusSnapshot {
        queue.sync {
            evaluateLocked(forceRefresh: true)
            return latestSnapshot
        }
    }

    @discardableResult
    public func resetStuckSleepDisabled() -> AwakeStatusSnapshot {
        queue.sync {
            _ = try? helperClient.send(
                SleepLeaseRequest(action: .emergencyResetAll, ownerKey: ownerKey),
                timeout: 1.5
            )
            closedLidLeaseHeld = false
            lastLeaseRenewMonotonic = nil
            evaluateLocked(forceRefresh: true)
            return latestSnapshot
        }
    }

    public func currentStatus() -> AwakeStatusSnapshot {
        queue.sync {
            evaluateLocked()
            return latestSnapshot
        }
    }

    private func evaluateFromTimerLocked() {
        let now = monotonicNow()
        let wallNow = Date().timeIntervalSinceReferenceDate
        let wallJumped = lastEvaluatedWallTime.map { abs(wallNow - $0) > 10 } ?? true
        if !wallJumped, let lastEval = lastEvaluatedMonotonic, now - lastEval < Self.minTimerEvalIntervalSeconds {
            return
        }
        evaluateLocked()
    }

    private func loadSettingsLocked(now: TimeInterval, force: Bool) -> KouenSettings {
        if !force,
           let cached = cachedSettings,
           let loadedAt = cachedSettingsAtMonotonic,
           now - loadedAt < Self.settingsCacheTTLSeconds {
            return cached
        }
        let loaded = settingsProvider()
        cachedSettings = loaded
        cachedSettingsAtMonotonic = now
        return loaded
    }

    private func evaluateLocked(forceRefresh: Bool = false) {
        guard !isShuttingDown else { return }
        let now = monotonicNow()
        lastEvaluatedMonotonic = now
        lastEvaluatedWallTime = Date().timeIntervalSinceReferenceDate
        let settings = loadSettingsLocked(now: now, force: forceRefresh)

        // 1. Prune expired transient hints (e.g. GUI died without clearing OSC 9;4).
        transientHints = transientHints.filter { $0.value.expiresAt > now }

        // 2. Collect raw active work reasons.
        var workReasons = workSignalsProvider()
        for run in harnessRuns where run.state == .running {
            workReasons.append("Headless run (\(URL(fileURLWithPath: run.cwd).lastPathComponent))")
        }
        for hint in transientHints.values {
            workReasons.append(contentsOf: hint.reasons)
        }
        let uniqueWorkReasons = Array(Set(workReasons)).sorted()
        let rawWorkActive = !uniqueWorkReasons.isEmpty

        let graceSeconds = TimeInterval(max(0, settings.awake.transientGraceSeconds))
        if rawWorkActive {
            lastWorkReasons = uniqueWorkReasons
            workDebounceDeadlineMonotonic = now + graceSeconds
        } else if let deadline = workDebounceDeadlineMonotonic, now >= deadline {
            workDebounceDeadlineMonotonic = nil
            lastWorkReasons = []
        }
        let debouncedWorkActive = rawWorkActive || (workDebounceDeadlineMonotonic != nil)

        // 3. Evaluate manual timer / untilActiveWorkFinishes.
        var manualRemaining: Int?
        switch manualMode {
        case .off:
            break
        case .forDuration:
            if let deadline = manualDeadlineMonotonic {
                let left = deadline - now
                if left <= 0 {
                    manualMode = .off
                    manualDeadlineMonotonic = nil
                } else {
                    manualRemaining = Int(left.rounded(.up))
                }
            } else {
                manualMode = .off
            }
        case .indefinitely:
            break
        case .untilActiveWorkFinishes:
            if !debouncedWorkActive {
                manualMode = .off
            }
        }
        let manualActive = manualMode != .off

        // 4. Determine reasons & idle assertion.
        var activeReasons: [String] = []
        if settings.awake.autoAwakeOnActiveWork, debouncedWorkActive {
            activeReasons.append(contentsOf: rawWorkActive ? uniqueWorkReasons : lastWorkReasons)
        }
        if manualActive {
            if let manualRemaining {
                activeReasons.append("Manual \(Self.formatRemaining(manualRemaining))")
            } else if manualMode == .untilActiveWorkFinishes {
                activeReasons.append("Manual until work finishes")
            } else {
                activeReasons.append("Manual indefinitely")
            }
        }

        let idleNeeded = (settings.awake.autoAwakeOnActiveWork && debouncedWorkActive) || manualActive
        let assertionReason = activeReasons.isEmpty
            ? "Kouen keeping Mac awake"
            : "Kouen keeping Mac awake (\(activeReasons.joined(separator: ", ")))"
        assertionHolder.setHeld(idleNeeded, reason: assertionReason)

        // 5. Evaluate safety guards & closed-lid lease.
        let safety = safetyMonitor.evaluate(settings: settings.awake)
        var pauseReasons = safety.pauseReasons
        if !settings.awake.closedLidEnabled {
            pauseReasons.append(.userDisabledClosedLid)
        }

        let wantsClosedLid = idleNeeded && settings.awake.closedLidEnabled && safety.allowsClosedLid
        let stateTransitioned = (lastIdleNeeded != idleNeeded) || (lastWantsClosedLid != wantsClosedLid)
        lastIdleNeeded = idleNeeded
        lastWantsClosedLid = wantsClosedLid

        let helperProbeInterval = (closedLidLeaseHeld || closedLidSleepPending)
            ? Self.activeHelperProbeIntervalSeconds
            : Self.heartbeatIntervalSeconds
        let shouldProbeHelper = forceRefresh
            || stateTransitioned
            || cachedHelperState == nil
            || (lastHelperProbeMonotonic.map { now - $0 >= helperProbeInterval } ?? true)

        var leaseResponse: SleepLeaseResponse?
        let helperProbe: ClosedLidHelperState
        if shouldProbeHelper {
            let (state, probeResp) = helperProbeWithResponse()
            cachedHelperState = state
            lastHelperProbeMonotonic = now
            helperProbe = state
            leaseResponse = probeResp
        } else {
            helperProbe = cachedHelperState ?? .notInstalled
        }
        var helperState = helperProbe

        if wantsClosedLid {
            if helperProbe == .ready || helperProbe == .installedUnreachable {
                let needsRenew = !closedLidLeaseHeld
                    || (lastLeaseRenewMonotonic.map { now - $0 >= Self.heartbeatIntervalSeconds } ?? true)
                if needsRenew {
                    let leaseReq = SleepLeaseRequest(
                        action: .acquireOrRenew,
                        ownerKey: ownerKey,
                        leaseID: Self.leaseID,
                        ttlSeconds: Self.defaultLeaseTTLSeconds,
                        reason: activeReasons.joined(separator: ", ")
                    )
                    if let resp = try? helperClient.send(leaseReq, timeout: 1.5), resp.ok {
                        leaseResponse = resp
                        closedLidLeaseHeld = !resp.activeLeases.isEmpty
                        lastLeaseRenewMonotonic = now
                        helperState = .ready
                        cachedHelperState = .ready
                        lastHelperProbeMonotonic = now
                    } else {
                        closedLidLeaseHeld = false
                        helperState = .installedUnreachable
                        cachedHelperState = .installedUnreachable
                        lastHelperProbeMonotonic = now
                        pauseReasons.append(.helperUnreachable)
                    }
                }
            } else {
                switch helperProbe {
                case .requiresApproval:
                    pauseReasons.append(.helperRequiresApproval)
                case .notInstalled, .legacyHelperPresent:
                    pauseReasons.append(.helperNotInstalled)
                case .ready, .installedUnreachable:
                    break
                }
            }
        } else if closedLidLeaseHeld {
            let relReq = SleepLeaseRequest(
                action: .release,
                ownerKey: ownerKey,
                leaseID: Self.leaseID
            )
            if let resp = try? helperClient.send(relReq, timeout: 1.5) {
                leaseResponse = resp
            }
            closedLidSleepPending = !safety.allowsClosedLid
            closedLidLeaseHeld = false
            lastLeaseRenewMonotonic = nil
        }

        // Reuse any response returned by the single helper probe above; only ping here when
        // probing ran without returning a status response (e.g. injected test probe).
        if shouldProbeHelper, leaseResponse == nil, helperState == .ready {
            if let statusResp = helperClient.ping(timeout: 0.5) {
                leaseResponse = statusResp
            } else {
                helperState = .installedUnreachable
                cachedHelperState = .installedUnreachable
                pauseReasons.append(.helperUnreachable)
                lastLeaseRenewMonotonic = nil
            }
        }

        let kernelDisabled = leaseResponse?.kernelSleepDisabled ?? kernelSleepReader()
        // Clearing SleepDisabled does not make macOS re-check a lid that is already closed, so a
        // battery or thermal cutoff would leave the closed Mac running. Ask it to sleep, and retry
        // each tick while the kernel still refuses.
        if closedLidSleepPending {
            if wantsClosedLid || !closedLidSleepExpected() {
                closedLidSleepPending = false
            } else if kernelDisabled != true, requestSystemSleep() {
                closedLidSleepPending = false
            }
        }
        // Between probes reuse the last leases the helper reported; an empty list here would read as
        // drift. The kernel state above is always read live.
        if leaseResponse != nil || shouldProbeHelper || helperState != .ready {
            lastHelperResponse = leaseResponse
        }
        let activeLeases = lastHelperResponse?.activeLeases ?? []
        let expectedDesired = lastHelperResponse?.desiredSleepDisabled ?? closedLidLeaseHeld
        let hasDrift = (kernelDisabled == true) && !expectedDesired && activeLeases.isEmpty

        latestSnapshot = AwakeStatusSnapshot(
            idleSleepHeld: idleNeeded,
            closedLidLeaseHeld: closedLidLeaseHeld,
            kernelSleepDisabled: kernelDisabled,
            hasKernelDrift: hasDrift,
            activeReasons: activeReasons,
            manualMode: manualMode,
            manualRemainingSeconds: manualRemaining,
            pauseReasons: Array(Set(pauseReasons)).sorted { $0.rawValue < $1.rawValue },
            helperState: helperState,
            thermalStateLabel: safety.thermalLevel.label,
            batteryPercent: safety.powerSource.batteryPercent,
            isOnAC: safety.powerSource.isOnAC,
            activeLeases: activeLeases
        )
    }

    private static func formatRemaining(_ seconds: Int) -> String {
        if seconds >= 3600 {
            let h = seconds / 3600
            let m = (seconds % 3600) / 60
            return m > 0 ? "\(h)h \(m)m" : "\(h)h"
        }
        if seconds >= 60 {
            return "\((seconds + 59) / 60)m"
        }
        return "\(seconds)s"
    }

    public static func defaultHelperProbe() -> ClosedLidHelperState {
        defaultHelperProbeWithResponse().0
    }

    static func defaultHelperProbeWithResponse() -> (ClosedLidHelperState, SleepLeaseResponse?) {
        #if os(macOS)
        if FileManager.default.fileExists(atPath: SleepHelperClient.socketPath),
           let resp = SleepHelperClient().ping(timeout: 0.4) {
            return (.ready, resp)
        }
        let systemPlist = "/Library/LaunchDaemons/com.vit129.kouen.sleep-helper.plist"
        if FileManager.default.fileExists(atPath: systemPlist) {
            return (.installedUnreachable, nil)
        }
        if FileManager.default.isExecutableFile(atPath: SleepHelperClient.legacyHelperPath) {
            return (.legacyHelperPresent, nil)
        }
        return (.notInstalled, nil)
        #else
        return (.notInstalled, nil)
        #endif
    }
}
