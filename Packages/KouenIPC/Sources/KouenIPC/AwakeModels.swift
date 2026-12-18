import Foundation

public enum ThermalCutoffLevel: String, Codable, Sendable, CaseIterable, Equatable {
    case serious
    case critical
}

public struct AwakeSettings: Codable, Sendable, Equatable {
    public var autoAwakeOnActiveWork: Bool
    public var closedLidEnabled: Bool
    public var keepAwakeForExternalAIApps: Bool
    public var closedLidForExternalAIApps: Bool
    public var minBatteryPercent: Int
    public var requireACForClosedLid: Bool
    public var thermalCutoff: ThermalCutoffLevel
    public var transientGraceSeconds: Int
    public var didMigrateLegacyDefaults: Bool

    public init(
        autoAwakeOnActiveWork: Bool = true,
        closedLidEnabled: Bool = true,
        keepAwakeForExternalAIApps: Bool = true,
        closedLidForExternalAIApps: Bool = false,
        minBatteryPercent: Int = 20,
        requireACForClosedLid: Bool = false,
        thermalCutoff: ThermalCutoffLevel = .serious,
        transientGraceSeconds: Int = 5,
        didMigrateLegacyDefaults: Bool = false
    ) {
        self.autoAwakeOnActiveWork = autoAwakeOnActiveWork
        self.closedLidEnabled = closedLidEnabled
        self.keepAwakeForExternalAIApps = keepAwakeForExternalAIApps
        self.closedLidForExternalAIApps = closedLidForExternalAIApps
        self.minBatteryPercent = max(0, min(95, minBatteryPercent))
        self.requireACForClosedLid = requireACForClosedLid
        self.thermalCutoff = thermalCutoff
        self.transientGraceSeconds = max(0, min(60, transientGraceSeconds))
        self.didMigrateLegacyDefaults = didMigrateLegacyDefaults
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AwakeSettings()
        autoAwakeOnActiveWork = try container.decodeIfPresent(Bool.self, forKey: .autoAwakeOnActiveWork) ?? defaults.autoAwakeOnActiveWork
        closedLidEnabled = try container.decodeIfPresent(Bool.self, forKey: .closedLidEnabled) ?? defaults.closedLidEnabled
        keepAwakeForExternalAIApps = try container.decodeIfPresent(Bool.self, forKey: .keepAwakeForExternalAIApps) ?? defaults.keepAwakeForExternalAIApps
        closedLidForExternalAIApps = try container.decodeIfPresent(Bool.self, forKey: .closedLidForExternalAIApps) ?? defaults.closedLidForExternalAIApps
        let rawBattery = try container.decodeIfPresent(Int.self, forKey: .minBatteryPercent) ?? defaults.minBatteryPercent
        minBatteryPercent = max(0, min(95, rawBattery))
        requireACForClosedLid = try container.decodeIfPresent(Bool.self, forKey: .requireACForClosedLid) ?? defaults.requireACForClosedLid
        thermalCutoff = try container.decodeIfPresent(ThermalCutoffLevel.self, forKey: .thermalCutoff) ?? defaults.thermalCutoff
        let rawGrace = try container.decodeIfPresent(Int.self, forKey: .transientGraceSeconds) ?? defaults.transientGraceSeconds
        transientGraceSeconds = max(0, min(60, rawGrace))
        didMigrateLegacyDefaults = try container.decodeIfPresent(Bool.self, forKey: .didMigrateLegacyDefaults) ?? defaults.didMigrateLegacyDefaults
    }
}

public enum ManualAwakeMode: Codable, Sendable, Equatable {
    case off
    case forDuration(seconds: Int)
    case indefinitely
    case untilActiveWorkFinishes
}

public enum SafetyPauseReason: String, Codable, Sendable, Equatable {
    case thermalSerious
    case thermalCritical
    case batteryLow
    case batteryOnUnpluggedACOnly
    case helperNotInstalled
    case helperRequiresApproval
    case helperUnreachable
    case userDisabledClosedLid
}

public enum ClosedLidHelperState: String, Codable, Sendable, Equatable {
    case notInstalled
    case requiresApproval
    case ready
    case installedUnreachable
    case legacyHelperPresent
}

public struct AwakeLeaseSummary: Codable, Sendable, Equatable {
    public let ownerKey: String
    public let leaseID: String
    public let reason: String
    public let expiresAt: Date

    public init(ownerKey: String, leaseID: String, reason: String, expiresAt: Date) {
        self.ownerKey = ownerKey
        self.leaseID = leaseID
        self.reason = reason
        self.expiresAt = expiresAt
    }
}

public struct AwakeStatusSnapshot: Codable, Sendable, Equatable {
    public let idleSleepHeld: Bool
    public let closedLidLeaseHeld: Bool
    public let kernelSleepDisabled: Bool?
    public let hasKernelDrift: Bool
    public let activeReasons: [String]
    public let manualMode: ManualAwakeMode
    public let manualRemainingSeconds: Int?
    public let pauseReasons: [SafetyPauseReason]
    public let helperState: ClosedLidHelperState
    public let thermalStateLabel: String
    public let batteryPercent: Int?
    public let isOnAC: Bool
    public let activeLeases: [AwakeLeaseSummary]

    public init(
        idleSleepHeld: Bool = false,
        closedLidLeaseHeld: Bool = false,
        kernelSleepDisabled: Bool? = nil,
        hasKernelDrift: Bool = false,
        activeReasons: [String] = [],
        manualMode: ManualAwakeMode = .off,
        manualRemainingSeconds: Int? = nil,
        pauseReasons: [SafetyPauseReason] = [],
        helperState: ClosedLidHelperState = .notInstalled,
        thermalStateLabel: String = "Nominal",
        batteryPercent: Int? = nil,
        isOnAC: Bool = true,
        activeLeases: [AwakeLeaseSummary] = []
    ) {
        self.idleSleepHeld = idleSleepHeld
        self.closedLidLeaseHeld = closedLidLeaseHeld
        self.kernelSleepDisabled = kernelSleepDisabled
        self.hasKernelDrift = hasKernelDrift
        self.activeReasons = activeReasons
        self.manualMode = manualMode
        self.manualRemainingSeconds = manualRemainingSeconds
        self.pauseReasons = pauseReasons
        self.helperState = helperState
        self.thermalStateLabel = thermalStateLabel
        self.batteryPercent = batteryPercent
        self.isOnAC = isOnAC
        self.activeLeases = activeLeases
    }
}
