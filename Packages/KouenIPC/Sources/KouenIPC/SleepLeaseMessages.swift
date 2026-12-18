import Foundation

public struct SleepLeaseRequest: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable, Equatable {
        case acquireOrRenew
        case release
        case releaseAllForOwner
        case emergencyResetAll
        case status
    }

    public let action: Action
    public let ownerKey: String
    public let leaseID: String?
    public let ttlSeconds: Int?
    public let reason: String?

    public init(
        action: Action,
        ownerKey: String,
        leaseID: String? = nil,
        ttlSeconds: Int? = nil,
        reason: String? = nil
    ) {
        self.action = action
        self.ownerKey = ownerKey
        self.leaseID = leaseID
        self.ttlSeconds = ttlSeconds
        self.reason = reason
    }
}

public struct SleepLeaseResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let error: String?
    public let desiredSleepDisabled: Bool
    public let kernelSleepDisabled: Bool?
    public let thermalCritical: Bool
    public let activeLeases: [AwakeLeaseSummary]

    public init(
        ok: Bool,
        error: String? = nil,
        desiredSleepDisabled: Bool = false,
        kernelSleepDisabled: Bool? = nil,
        thermalCritical: Bool = false,
        activeLeases: [AwakeLeaseSummary] = []
    ) {
        self.ok = ok
        self.error = error
        self.desiredSleepDisabled = desiredSleepDisabled
        self.kernelSleepDisabled = kernelSleepDisabled
        self.thermalCritical = thermalCritical
        self.activeLeases = activeLeases
    }
}
