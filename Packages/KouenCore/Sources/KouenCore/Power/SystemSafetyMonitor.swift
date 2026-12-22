#if os(macOS)
import Darwin
import Foundation
import IOKit.ps
#else
import Foundation
#endif
import KouenIPC

/// Continuous monotonic timestamp helper (advances across macOS sleep, immune to wall-clock jumps).
public enum MonotonicClock {
    public static func nowSeconds() -> TimeInterval {
        #if os(macOS)
        let ns = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        return TimeInterval(ns) / 1_000_000_000.0
        #else
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000.0
        #endif
    }
}

public struct PowerSourceSnapshot: Sendable, Equatable {
    public let hasBattery: Bool
    public let isOnAC: Bool
    public let batteryPercent: Int?

    public init(hasBattery: Bool, isOnAC: Bool, batteryPercent: Int?) {
        self.hasBattery = hasBattery
        self.isOnAC = isOnAC
        self.batteryPercent = batteryPercent
    }

    public static let desktopAC = PowerSourceSnapshot(hasBattery: false, isOnAC: true, batteryPercent: nil)
}

public enum SystemThermalLevel: Int, Comparable, Sendable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    public static func < (lhs: SystemThermalLevel, rhs: SystemThermalLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        }
    }
}

public struct SafetyEvaluation: Sendable, Equatable {
    public let allowsClosedLid: Bool
    public let pauseReasons: [SafetyPauseReason]
    public let thermalLevel: SystemThermalLevel
    public let thermalCooldownRemainingSeconds: Int?
    public let powerSource: PowerSourceSnapshot

    public init(
        allowsClosedLid: Bool,
        pauseReasons: [SafetyPauseReason],
        thermalLevel: SystemThermalLevel,
        thermalCooldownRemainingSeconds: Int?,
        powerSource: PowerSourceSnapshot
    ) {
        self.allowsClosedLid = allowsClosedLid
        self.pauseReasons = pauseReasons
        self.thermalLevel = thermalLevel
        self.thermalCooldownRemainingSeconds = thermalCooldownRemainingSeconds
        self.powerSource = powerSource
    }
}

/// Evaluates macOS thermal and battery/AC safety policies with hysteresis so closed-lid
/// keep-awake never overheats a closed MacBook or drains battery completely.
/// @unchecked Sendable: all mutable state is guarded by `lock`.
public final class SystemSafetyMonitor: @unchecked Sendable {
    public static let shared = SystemSafetyMonitor()
    public static let defaultThermalCooldownSeconds: TimeInterval = 60
    public static let batteryResumeHysteresis = 3

    private let lock = NSLock()
    private let clock: @Sendable () -> TimeInterval
    private let thermalProvider: @Sendable () -> SystemThermalLevel
    private let powerProvider: @Sendable () -> PowerSourceSnapshot
    private let thermalCooldownSeconds: TimeInterval

    private var thermalPaused = false
    private var thermalRecoveryStart: TimeInterval?
    private var lastEvaluation: TimeInterval?
    private var batteryPaused = false
    private var observersStarted = false
    private var changeHandlers: [UUID: @Sendable () -> Void] = [:]

    #if os(macOS)
    private var thermalObserver: NSObjectProtocol?
    private var powerRunLoopSource: CFRunLoopSource?
    #endif

    public init(
        clock: @escaping @Sendable () -> TimeInterval = { MonotonicClock.nowSeconds() },
        thermalProvider: @escaping @Sendable () -> SystemThermalLevel = SystemSafetyMonitor.liveThermalLevel,
        powerProvider: @escaping @Sendable () -> PowerSourceSnapshot = SystemSafetyMonitor.livePowerSource,
        thermalCooldownSeconds: TimeInterval = SystemSafetyMonitor.defaultThermalCooldownSeconds
    ) {
        self.clock = clock
        self.thermalProvider = thermalProvider
        self.powerProvider = powerProvider
        self.thermalCooldownSeconds = max(0, thermalCooldownSeconds)
    }

    public func startMonitoring() {
        #if os(macOS)
        lock.lock()
        guard !observersStarted else { lock.unlock(); return }
        observersStarted = true
        lock.unlock()

        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.notifyObservers()
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let monitor = Unmanaged<SystemSafetyMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.notifyObservers()
        }, context)?.takeRetainedValue() {
            lock.lock()
            powerRunLoopSource = source
            lock.unlock()
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        #endif
    }

    public func stopMonitoring() {
        #if os(macOS)
        lock.lock()
        observersStarted = false
        let obs = thermalObserver
        thermalObserver = nil
        let src = powerRunLoopSource
        powerRunLoopSource = nil
        lock.unlock()

        if let obs { NotificationCenter.default.removeObserver(obs) }
        if let src { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        #endif
    }

    @discardableResult
    public func addChangeObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        changeHandlers[id] = handler
        lock.unlock()
        return id
    }

    public func removeChangeObserver(_ id: UUID) {
        lock.lock()
        changeHandlers.removeValue(forKey: id)
        lock.unlock()
    }

    public func evaluate(settings: AwakeSettings) -> SafetyEvaluation {
        let now = clock()
        let thermal = thermalProvider()
        let power = powerProvider()

        lock.lock()
        defer { lock.unlock() }

        var reasons: [SafetyPauseReason] = []
        var cooldownRemaining: Int?
        // The daemon evaluates every few seconds, so a gap this long means the Mac was asleep,
        // which is when it cools. macOS wakes a closed Mac for only a few seconds at a time, too
        // short to sit through the cooldown again.
        let sleptThroughCooldown = lastEvaluation.map { now - $0 >= thermalCooldownSeconds } ?? false
        lastEvaluation = now

        // 1. Thermal evaluation with 60s continuous recovery cooldown.
        let cutoffLevel: SystemThermalLevel = settings.thermalCutoff == .critical ? .critical : .serious
        if thermal >= cutoffLevel {
            thermalPaused = true
            thermalRecoveryStart = nil
            reasons.append(thermal == .critical ? .thermalCritical : .thermalSerious)
        } else if thermalPaused {
            if let recoveryStart = thermalRecoveryStart {
                let elapsed = now - recoveryStart
                if elapsed >= thermalCooldownSeconds {
                    thermalPaused = false
                    thermalRecoveryStart = nil
                } else {
                    cooldownRemaining = max(1, Int((thermalCooldownSeconds - elapsed).rounded(.up)))
                    reasons.append(.thermalSerious)
                }
            } else {
                thermalRecoveryStart = now
                if thermalCooldownSeconds > 0, !sleptThroughCooldown {
                    cooldownRemaining = Int(thermalCooldownSeconds.rounded(.up))
                    reasons.append(.thermalSerious)
                } else {
                    thermalPaused = false
                    thermalRecoveryStart = nil
                }
            }
        }

        // 2. Battery / AC evaluation (desktop Macs with no battery are never blocked).
        if power.hasBattery {
            if power.isOnAC {
                // Connecting AC immediately clears any low-battery pause latch.
                batteryPaused = false
            } else if settings.requireACForClosedLid {
                reasons.append(.batteryOnUnpluggedACOnly)
            } else if settings.minBatteryPercent > 0, let pct = power.batteryPercent {
                if pct <= settings.minBatteryPercent {
                    batteryPaused = true
                } else if batteryPaused, pct >= min(100, settings.minBatteryPercent + Self.batteryResumeHysteresis) {
                    batteryPaused = false
                }
                if batteryPaused {
                    reasons.append(.batteryLow)
                }
            } else {
                batteryPaused = false
            }
        } else {
            batteryPaused = false
        }

        return SafetyEvaluation(
            allowsClosedLid: reasons.isEmpty,
            pauseReasons: reasons,
            thermalLevel: thermal,
            thermalCooldownRemainingSeconds: cooldownRemaining,
            powerSource: power
        )
    }

    private func notifyObservers() {
        lock.lock()
        let handlers = Array(changeHandlers.values)
        lock.unlock()
        for handler in handlers { handler() }
    }

    public static func liveThermalLevel() -> SystemThermalLevel {
        #if os(macOS)
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
        #else
        return .nominal
        #endif
    }

    public static func livePowerSource() -> PowerSourceSnapshot {
        #if os(macOS)
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
              !list.isEmpty
        else {
            return .desktopAC
        }
        var foundBattery = false
        var batteryPercent: Int?
        var anyAC = false

        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            let type = desc[kIOPSTypeKey] as? String
            if type == kIOPSInternalBatteryType {
                foundBattery = true
                if let state = desc[kIOPSPowerSourceStateKey] as? String, state == kIOPSACPowerValue {
                    anyAC = true
                }
                if let current = desc[kIOPSCurrentCapacityKey] as? Int,
                   let maxCap = desc[kIOPSMaxCapacityKey] as? Int, maxCap > 0 {
                    batteryPercent = max(0, min(100, Int((Double(current) * 100.0 / Double(maxCap)).rounded())))
                }
            }
        }
        guard foundBattery else { return .desktopAC }
        return PowerSourceSnapshot(hasBattery: true, isOnAC: anyAC, batteryPercent: batteryPercent)
        #else
        return .desktopAC
        #endif
    }
}
