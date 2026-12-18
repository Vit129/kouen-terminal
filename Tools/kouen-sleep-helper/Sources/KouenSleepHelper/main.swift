import Darwin
import Foundation
import IOKit
import KouenIPC
import KouenSleepHelperCore
import Security

private enum LiveSystemBridge {
    static let socketPath = "/var/run/kouen-sleep-helper.sock"
    static let maxConcurrentConnections = 16

    static func monotonicNow() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000.0
    }

    static func isPIDAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    static func startToken(for pid: Int32) -> HelperStartToken? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard bytes == size else { return nil }
        return HelperStartToken(sec: UInt64(info.pbi_start_tvsec), usec: UInt64(info.pbi_start_tvusec))
    }

    static func executablePath(of pid: Int32) -> String? {
        guard pid > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func consoleUserUID() -> UInt32? {
        var st = stat()
        guard stat("/dev/console", &st) == 0 else { return nil }
        return st.st_uid
    }

    static func selfTeamIdentifier() -> String? {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else { return nil }
        if let flags = info[kSecCodeInfoFlags as String] as? UInt32,
           (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0 {
            return nil
        }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }

    static func verifyPeerSignature(pid: Int32, expectedTeamID: String?) -> Bool {
        guard let expectedTeamID, !expectedTeamID.isEmpty else {
            // Ad-hoc/self-built helper cannot enforce Team ID on peers.
            return true
        }
        var guest: SecCode?
        let attrs = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &guest) == errSecSuccess, let guest else {
            return false
        }
        guard SecCodeCheckValidity(guest, [], nil) == errSecSuccess else {
            return false
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(guest, [], &staticCode) == errSecSuccess, let staticCode else {
            return false
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return false
        }
        let identifier = info[kSecCodeInfoIdentifier as String] as? String ?? ""
        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String ?? ""
        return identifier.hasPrefix("com.vit129.kouen") && teamID == expectedTeamID
    }

    static func readKernelSleepDisabled() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "SleepDisabled" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return false
        }
        if let boolVal = prop as? Bool { return boolVal }
        if let numVal = prop as? NSNumber { return numVal.boolValue }
        return false
    }

    @discardableResult
    static func runPmsetDisableSleep(_ disabled: Bool) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-a", "disablesleep", disabled ? "1" : "0"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return false
        }
        if done.wait(timeout: .now() + 3) == .timedOut {
            process.terminate()
            return false
        }
        return process.terminationStatus == 0
    }
}

/// @unchecked Sendable: server socket/signal/timer sources are confined to `serverQueue`.
private final class SleepHelperServer: @unchecked Sendable {
    private let ledger: SleepLeaseLedger
    private let expectedTeamID: String?
    private let requireSignature: Bool
    private let serverQueue = DispatchQueue(label: "com.vit129.kouen.sleep-helper.server")
    private let clientSemaphore = DispatchSemaphore(value: LiveSystemBridge.maxConcurrentConnections)
    private var acceptSource: DispatchSourceRead?
    private var watchdogTimer: DispatchSourceTimer?
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private var listenFD: Int32 = -1

    init() {
        let teamID = LiveSystemBridge.selfTeamIdentifier()
        self.expectedTeamID = teamID
        self.requireSignature = teamID != nil
        self.ledger = SleepLeaseLedger(
            monotonicNow: { LiveSystemBridge.monotonicNow() },
            processProbe: HelperProcessProbe(
                isPIDAlive: { LiveSystemBridge.isPIDAlive($0) },
                startToken: { LiveSystemBridge.startToken(for: $0) }
            ),
            kernelSleepDisabled: { LiveSystemBridge.readKernelSleepDisabled() },
            setPmsetSleepDisabled: { LiveSystemBridge.runPmsetDisableSleep($0) },
            isThermalCritical: { ProcessInfo.processInfo.thermalState == .critical }
        )
    }

    func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        // Reset any stale disablesleep=1 immediately on helper boot.
        _ = ledger.tickWatchdog()

        let fd = openListeningSocket(path: LiveSystemBridge.socketPath)
        guard fd >= 0 else {
            fputs("KouenSleepHelper: failed to bind \(LiveSystemBridge.socketPath) (errno=\(errno))\n", stderr)
            exit(1)
        }
        self.listenFD = fd

        let acceptSrc = DispatchSource.makeReadSource(fileDescriptor: fd, queue: serverQueue)
        acceptSrc.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        acceptSrc.resume()
        self.acceptSource = acceptSrc

        let watchdog = DispatchSource.makeTimerSource(queue: serverQueue)
        watchdog.schedule(deadline: .now() + 5, repeating: 5)
        watchdog.setEventHandler { [weak self] in
            _ = self?.ledger.tickWatchdog()
        }
        watchdog.resume()
        self.watchdogTimer = watchdog

        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: serverQueue)
        term.setEventHandler { [weak self] in self?.shutdownAndExit() }
        term.resume()
        self.sigTermSource = term

        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: serverQueue)
        intr.setEventHandler { [weak self] in self?.shutdownAndExit() }
        intr.resume()
        self.sigIntSource = intr

        dispatchMain()
    }

    private func shutdownAndExit() -> Never {
        acceptSource?.cancel()
        watchdogTimer?.cancel()
        if listenFD >= 0 {
            close(listenFD)
            unlink(LiveSystemBridge.socketPath)
        }
        _ = LiveSystemBridge.runPmsetDisableSleep(false)
        exit(0)
    }

    private func openListeningSocket(path: String) -> Int32 {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < sunPathCapacity else {
            close(fd)
            return -1
        }
        path.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                let dest = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
                strncpy(dest, cstr, sunPathCapacity - 1)
                dest[sunPathCapacity - 1] = 0
            }
        }
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            close(fd)
            return -1
        }
        chmod(path, 0o666)
        guard listen(fd, 32) == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    private func acceptPendingConnections() {
        while true {
            let flags: Int32 = fcntl(listenFD, F_GETFL, 0)
            if flags >= 0, (flags & O_NONBLOCK) == 0 {
                _ = fcntl(listenFD, F_SETFL, flags | O_NONBLOCK)
            }
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { break }
                break
            }
            if clientSemaphore.wait(timeout: .now()) == .timedOut {
                close(clientFD)
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    close(clientFD)
                    self?.clientSemaphore.signal()
                }
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 1, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let creds = readPeerCredentials(fd: fd),
              SleepLeasePeerValidator.validate(
                  credentials: creds,
                  consoleUserUID: LiveSystemBridge.consoleUserUID(),
                  requireSignature: requireSignature
              )
        else {
            return
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while buffer.count <= SleepHelperFrameCodec.maxFrameBytes + 4 {
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk.prefix(n))
                do {
                    if let req = try SleepHelperFrameCodec.decode(SleepLeaseRequest.self, from: &buffer) {
                        let resp = ledger.handle(req, peerPID: creds.pid)
                        if let encoded = try? SleepHelperFrameCodec.encode(resp) {
                            writeAll(encoded, to: fd)
                        }
                        return
                    }
                } catch {
                    let errResp = SleepLeaseResponse(ok: false, error: "invalid request frame")
                    if let encoded = try? SleepHelperFrameCodec.encode(errResp) {
                        writeAll(encoded, to: fd)
                    }
                    return
                }
            } else if n == 0 {
                return
            } else if errno == EINTR {
                continue
            } else {
                return
            }
        }
    }

    private func readPeerCredentials(fd: Int32) -> SleepHelperPeerCredentials? {
        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen) == 0 else {
            return nil
        }
        var pid: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLen) == 0 else {
            return nil
        }
        let path = LiveSystemBridge.executablePath(of: pid)
        let sigOK = LiveSystemBridge.verifyPeerSignature(pid: pid, expectedTeamID: expectedTeamID)
        return SleepHelperPeerCredentials(
            uid: cred.cr_uid,
            pid: pid,
            executablePath: path,
            signatureValid: sigOK
        )
    }

    private func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = write(fd, base.advanced(by: sent), raw.count - sent)
                if n > 0 { sent += n; continue }
                if n < 0, errno == EINTR { continue }
                return
            }
        }
    }
}

private let server = SleepHelperServer()
server.run()
