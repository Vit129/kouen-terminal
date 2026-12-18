#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import KouenIPC

public protocol SleepHelperClientProtocol: Sendable {
    func send(_ request: SleepLeaseRequest, timeout: TimeInterval) throws -> SleepLeaseResponse
    func ping(timeout: TimeInterval) -> SleepLeaseResponse?
}

/// Non-blocking bounded Unix-socket client for `KouenSleepHelper`.
/// Must never be invoked synchronously on `@MainActor`.
public final class SleepHelperClient: SleepHelperClientProtocol, @unchecked Sendable {
    public static let socketPath = "/var/run/kouen-sleep-helper.sock"
    public static let legacyHelperPath = "/Library/PrivilegedHelperTools/kouen-pmset"
    public static let legacySudoersPath = "/etc/sudoers.d/kouen-pmset"
    public static let maxFrameBytes = 65_536

    public let path: String

    public init(socketPath: String = SleepHelperClient.socketPath) {
        self.path = socketPath
    }

    public func send(_ request: SleepLeaseRequest, timeout: TimeInterval = 1.5) throws -> SleepLeaseResponse {
        #if os(macOS)
        let fd = try EndpointConnector.connect(.unix(path: path))
        defer { sysClose(fd) }
        return try UnixSocketIO.sendAndReceiveFrame(
            fd: fd,
            request: request,
            maxPayloadLength: Self.maxFrameBytes,
            timeout: timeout
        )
        #else
        throw EndpointError.notYetSupported("SleepHelper is macOS-only")
        #endif
    }

    public func ping(timeout: TimeInterval = 0.5) -> SleepLeaseResponse? {
        try? send(SleepLeaseRequest(action: .status, ownerKey: "ping"), timeout: timeout)
    }
}
