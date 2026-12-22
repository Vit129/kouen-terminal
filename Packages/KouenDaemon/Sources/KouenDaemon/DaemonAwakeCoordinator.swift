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
    private let closedLidSleepExpected: @Sendable () -> Bool
    private let requestSystemSleep: @Sendable () -> Bool
    private let ownerKey: String

    private var harnessRuns: [ClaudeCodeHarness.RunSummary] = []
    private var transientHints: [String: TransientHint] = [:]
    private var manualMode: ManualAwakeMode = .off
    private var manualDeadlineMonotonic: TimeInterval?
    private var workDebounceDeadlineMonotonic: TimeInterval?
    private var lastWorkReasons: [String] = []
    private var lastLeaseRenewMonotonic: TimeInterval?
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
        helperInstalledProbe: @escaping @Sendable () -> ClosedLidHelperState = DaemonAwakeCoordinator.defaultHelperProbe,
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
        self.helperInstalledProbe = helperInstalledProbe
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
                self?.evaluateLocked()
            }
            timer.resume()
            self.ticker = timer
            // `ticker` stops counting while the Mac sleeps. A wall-clock timer is already due on
            // wake, so a wake that lasts a few seconds still gets a check. Both are kept because
            // setting the clock back would stall this one.
            let wakeTimer = DispatchSource.makeTimerSource(queue: self.queue)
            wakeTimer.schedule(wallDeadline: .now() + 5, repeating: 5)
            wakeTimer.setEventHandler { [weak self] in
                self?.evaluateLocked()
            }
            wakeTimer.resume()
            self.wakeTicker = wakeTimer
            self.evaluateLocked()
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
            if active {
                let now = monotonicNow()
                transientHints[source] = TransientHint(
                    reasons: reasons.isEmpty ? ["Terminal activity"] : reasons,
                    expiresAt: now + max(1, ttlSeconds)
                )
            } else {
                transientHints.removeValue(forKey: source)
            }
            evaluateLocked()
        }
    }

    public func clearTransientHints(forSourcePrefix prefix: String) {
        queue.sync {
            transientHints = transientHints.filter { !$0.key.hasPrefix(prefix) }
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
            evaluateLocked()
            return latestSnapshot
        }
    }

    @discardableResult
    public func reloadSettings() -> AwakeStatusSnapshot {
        queue.sync {
            evaluateLocked()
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
            evaluateLocked()
            return latestSnapshot
        }
    }

    public func currentStatus() -> AwakeStatusSnapshot {
        queue.sync {
            evaluateLocked()
            return latestSnapshot
        }
    }

    private func evaluateLocked() {
        guard !isShuttingDown else { return }
        let now = monotonicNow()
        let settings = settingsProvider()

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

        let helperProbe = helperInstalledProbe()
        var helperState = helperProbe
        var leaseResponse: SleepLeaseResponse?

        let wantsClosedLid = idleNeeded && settings.awake.closedLidEnabled && safety.allowsClosedLid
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
                    } else {
                        closedLidLeaseHeld = false
                        helperState = .installedUnreachable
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

        if leaseResponse == nil, helperState == .ready, let statusResp = helperClient.ping(timeout: 0.5) {
            leaseResponse = statusResp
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
        let activeLeases = leaseResponse?.activeLeases ?? []
        let expectedDesired = leaseResponse?.desiredSleepDisabled ?? closedLidLeaseHeld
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
        #if os(macOS)
        if FileManager.default.fileExists(atPath: SleepHelperClient.socketPath),
           SleepHelperClient().ping(timeout: 0.4) != nil {
            return .ready
        }
        let systemPlist = "/Library/LaunchDaemons/com.vit129.kouen.sleep-helper.plist"
        if FileManager.default.fileExists(atPath: systemPlist) {
            return .installedUnreachable
        }
        if FileManager.default.isExecutableFile(atPath: SleepHelperClient.legacyHelperPath) {
            return .legacyHelperPresent
        }
        return .notInstalled
        #else
        return .notInstalled
        #endif
    }
}
