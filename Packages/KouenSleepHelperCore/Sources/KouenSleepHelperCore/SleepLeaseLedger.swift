import Foundation
import KouenIPC

public struct HelperStartToken: Equatable, Sendable {
    public let sec: UInt64
    public let usec: UInt64

    public init(sec: UInt64, usec: UInt64) {
        self.sec = sec
        self.usec = usec
    }
}

public struct HelperProcessProbe: Sendable {
    public let isPIDAlive: @Sendable (Int32) -> Bool
    public let startToken: @Sendable (Int32) -> HelperStartToken?

    public init(
        isPIDAlive: @escaping @Sendable (Int32) -> Bool,
        startToken: @escaping @Sendable (Int32) -> HelperStartToken?
    ) {
        self.isPIDAlive = isPIDAlive
        self.startToken = startToken
    }
}

public struct SleepHelperPeerCredentials: Sendable, Equatable {
    public let uid: UInt32
    public let pid: Int32
    public let executablePath: String?
    public let signatureValid: Bool

    public init(uid: UInt32, pid: Int32, executablePath: String?, signatureValid: Bool) {
        self.uid = uid
        self.pid = pid
        self.executablePath = executablePath
        self.signatureValid = signatureValid
    }
}

public enum SleepLeasePeerValidator {
    public static let allowedExecutableBasenames: Set<String> = ["Kouen", "KouenDaemon", "kouen-cli"]

    public static func validate(
        credentials: SleepHelperPeerCredentials,
        consoleUserUID: UInt32?,
        requireSignature: Bool
    ) -> Bool {
        guard credentials.pid > 1 else { return false }
        let uidAllowed = credentials.uid == 0 || (consoleUserUID != nil && credentials.uid == consoleUserUID)
        guard uidAllowed else { return false }
        guard let path = credentials.executablePath, !path.isEmpty else { return false }
        let basename = URL(fileURLWithPath: path).lastPathComponent
        guard allowedExecutableBasenames.contains(basename) else { return false }
        if requireSignature && !credentials.signatureValid {
            return false
        }
        return true
    }
}

public enum SleepHelperFrameCodec {
    public static let maxFrameBytes = 65_536

    public enum CodecError: Error, Equatable {
        case frameTooLarge(Int)
        case invalidPayload
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoded = try IPCCodec.encode(value)
        let payloadCount = max(0, encoded.count - 4)
        guard payloadCount <= maxFrameBytes else {
            throw CodecError.frameTooLarge(payloadCount)
        }
        return encoded
    }

    public static func decode<T: Decodable>(_ type: T.Type, from buffer: inout Data) throws -> T? {
        guard buffer.count >= 4 else { return nil }
        let b = buffer.startIndex
        let length = (UInt32(buffer[b]) << 24)
            | (UInt32(buffer[b + 1]) << 16)
            | (UInt32(buffer[b + 2]) << 8)
            | UInt32(buffer[b + 3])
        guard Int(length) <= maxFrameBytes else {
            throw CodecError.frameTooLarge(Int(length))
        }
        var offset = 0
        guard let payload = try IPCCodec.extractPayload(from: buffer, at: &offset) else {
            return nil
        }
        buffer.removeFirst(offset)
        do {
            return try JSONDecoder().decode(T.self, from: payload)
        } catch {
            throw CodecError.invalidPayload
        }
    }
}

/// Pure, thread-safe lease ledger controlling `pmset -a disablesleep 0|1` transitions.
/// @unchecked Sendable: all mutable state is serialized by `lock`.
public final class SleepLeaseLedger: @unchecked Sendable {
    public static let minTTLSeconds = 15
    public static let defaultTTLSeconds = 60
    public static let maxTTLSeconds = 90
    public static let maxLeasesPerOwner = 16
    public static let maxTotalLeases = 64
    public static let maxReasonLength = 256

    private struct LeaseKey: Hashable {
        let ownerKey: String
        let leaseID: String
    }

    private struct LeaseEntry {
        let key: LeaseKey
        let pid: Int32
        let startToken: HelperStartToken?
        let reason: String
        var expiresAtMonotonic: TimeInterval
        var expiresAtWall: Date
    }

    private let lock = NSLock()
    private var leases: [LeaseKey: LeaseEntry] = [:]

    private let monotonicNow: @Sendable () -> TimeInterval
    private let wallNow: @Sendable () -> Date
    private let processProbe: HelperProcessProbe
    private let kernelSleepDisabled: @Sendable () -> Bool?
    private let setPmsetSleepDisabled: @Sendable (Bool) -> Bool
    private let isThermalCritical: @Sendable () -> Bool

    public init(
        monotonicNow: @escaping @Sendable () -> TimeInterval,
        wallNow: @escaping @Sendable () -> Date = { Date() },
        processProbe: HelperProcessProbe,
        kernelSleepDisabled: @escaping @Sendable () -> Bool?,
        setPmsetSleepDisabled: @escaping @Sendable (Bool) -> Bool,
        isThermalCritical: @escaping @Sendable () -> Bool
    ) {
        self.monotonicNow = monotonicNow
        self.wallNow = wallNow
        self.processProbe = processProbe
        self.kernelSleepDisabled = kernelSleepDisabled
        self.setPmsetSleepDisabled = setPmsetSleepDisabled
        self.isThermalCritical = isThermalCritical
    }

    public func handle(_ request: SleepLeaseRequest, peerPID: Int32) -> SleepLeaseResponse {
        lock.lock()
        defer { lock.unlock() }

        let now = monotonicNow()
        let wall = wallNow()
        evictExpiredAndDeadLocked(now: now)

        switch request.action {
        case .status:
            let thermalCritical = isThermalCritical()
            let desired = !leases.isEmpty && !thermalCritical
            let actual = kernelSleepDisabled()
            return makeResponseLocked(ok: true, error: nil, desired: desired, actual: actual, thermalCritical: thermalCritical)

        case .emergencyResetAll:
            leases.removeAll()
            let thermalCritical = isThermalCritical()
            let actual = kernelSleepDisabled()
            if actual != false {
                _ = setPmsetSleepDisabled(false)
            }
            return makeResponseLocked(ok: true, error: nil, desired: false, actual: kernelSleepDisabled(), thermalCritical: thermalCritical)

        case .release:
            guard peerPID > 1 else {
                return makeResponseLocked(ok: false, error: "invalid peer PID", desired: desiredLocked(), actual: kernelSleepDisabled(), thermalCritical: isThermalCritical())
            }
            guard !request.ownerKey.isEmpty, let leaseID = request.leaseID, !leaseID.isEmpty else {
                return makeResponseLocked(ok: false, error: "ownerKey and leaseID required", desired: desiredLocked(), actual: kernelSleepDisabled(), thermalCritical: isThermalCritical())
            }
            leases.removeValue(forKey: LeaseKey(ownerKey: request.ownerKey, leaseID: leaseID))
            return reconcileAndRespondLocked(ok: true, error: nil)

        case .releaseAllForOwner:
            guard !request.ownerKey.isEmpty else {
                return makeResponseLocked(ok: false, error: "ownerKey required", desired: desiredLocked(), actual: kernelSleepDisabled(), thermalCritical: isThermalCritical())
            }
            leases = leases.filter { $0.key.ownerKey != request.ownerKey }
            return reconcileAndRespondLocked(ok: true, error: nil)

        case .acquireOrRenew:
            guard peerPID > 1 else {
                return makeResponseLocked(ok: false, error: "invalid peer PID", desired: desiredLocked(), actual: kernelSleepDisabled(), thermalCritical: isThermalCritical())
            }
            let ownerKey = Self.sanitizeText(request.ownerKey, maxLen: 128)
            let leaseID = Self.sanitizeText(request.leaseID ?? "", maxLen: 128)
            guard !ownerKey.isEmpty, !leaseID.isEmpty else {
                return makeResponseLocked(ok: false, error: "ownerKey and leaseID required", desired: desiredLocked(), actual: kernelSleepDisabled(), thermalCritical: isThermalCritical())
            }
            let key = LeaseKey(ownerKey: ownerKey, leaseID: leaseID)
            if leases[key] == nil {
                if leases.count >= Self.maxTotalLeases {
                    return makeResponseLocked(ok: false, error: "global lease limit reached", desired: desiredLocked(), actual: kernelSleepDisabled(), thermalCritical: isThermalCritical())
                }
                let ownerCount = leases.keys.filter { $0.ownerKey == ownerKey }.count
                if ownerCount >= Self.maxLeasesPerOwner {
                    return makeResponseLocked(ok: false, error: "per-owner lease limit reached", desired: desiredLocked(), actual: kernelSleepDisabled(), thermalCritical: isThermalCritical())
                }
            }
            let clampedTTL = Self.clampTTL(request.ttlSeconds)
            let reason = Self.sanitizeText(request.reason ?? "Kouen active", maxLen: Self.maxReasonLength)
            let token = processProbe.startToken(peerPID)
            leases[key] = LeaseEntry(
                key: key,
                pid: peerPID,
                startToken: token,
                reason: reason.isEmpty ? "Kouen active" : reason,
                expiresAtMonotonic: now + TimeInterval(clampedTTL),
                expiresAtWall: wall.addingTimeInterval(TimeInterval(clampedTTL))
            )
            return reconcileAndRespondLocked(ok: true, error: nil)
        }
    }

    @discardableResult
    public func tickWatchdog() -> SleepLeaseResponse {
        lock.lock()
        defer { lock.unlock() }
        evictExpiredAndDeadLocked(now: monotonicNow())
        return reconcileAndRespondLocked(ok: true, error: nil)
    }

    public static func clampTTL(_ raw: Int?) -> Int {
        guard let raw else { return defaultTTLSeconds }
        return max(minTTLSeconds, min(maxTTLSeconds, raw))
    }

    public static func sanitizeText(_ raw: String, maxLen: Int) -> String {
        let strippedScalars = raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        }
        let cleaned = String(String.UnicodeScalarView(strippedScalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= maxLen { return cleaned }
        return String(cleaned.prefix(maxLen))
    }

    private func desiredLocked() -> Bool {
        !leases.isEmpty && !isThermalCritical()
    }

    private func evictExpiredAndDeadLocked(now: TimeInterval) {
        leases = leases.filter { _, entry in
            guard now < entry.expiresAtMonotonic else { return false }
            guard entry.pid > 1, processProbe.isPIDAlive(entry.pid) else { return false }
            if let expectedToken = entry.startToken {
                guard let currentToken = processProbe.startToken(entry.pid),
                      currentToken == expectedToken else {
                    return false
                }
            }
            return true
        }
    }

    private func reconcileAndRespondLocked(ok: Bool, error: String?) -> SleepLeaseResponse {
        let thermalCritical = isThermalCritical()
        let desired = !leases.isEmpty && !thermalCritical
        let actualBefore = kernelSleepDisabled()
        var actualAfter = actualBefore
        var finalOK = ok
        var finalError = error

        if actualBefore != desired {
            if setPmsetSleepDisabled(desired) {
                actualAfter = kernelSleepDisabled() ?? desired
            } else {
                finalOK = false
                finalError = finalError ?? "pmset execution failed"
            }
        }
        return makeResponseLocked(ok: finalOK, error: finalError, desired: desired, actual: actualAfter, thermalCritical: thermalCritical)
    }

    private func makeResponseLocked(
        ok: Bool,
        error: String?,
        desired: Bool,
        actual: Bool?,
        thermalCritical: Bool
    ) -> SleepLeaseResponse {
        let summaries = leases.values
            .sorted { ($0.key.ownerKey, $0.key.leaseID) < ($1.key.ownerKey, $1.key.leaseID) }
            .map {
                AwakeLeaseSummary(
                    ownerKey: $0.key.ownerKey,
                    leaseID: $0.key.leaseID,
                    reason: $0.reason,
                    expiresAt: $0.expiresAtWall
                )
            }
        return SleepLeaseResponse(
            ok: ok,
            error: error,
            desiredSleepDisabled: desired,
            kernelSleepDisabled: actual,
            thermalCritical: thermalCritical,
            activeLeases: summaries
        )
    }
}
