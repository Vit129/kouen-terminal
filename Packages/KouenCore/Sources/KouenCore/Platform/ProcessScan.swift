#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Opaque per-process start-time identity used to guard against PID reuse between snapshot and SIGKILL.
public struct ProcessStartToken: Equatable, Sendable {
    public let sec: UInt64
    public let usec: UInt64

    public init(sec: UInt64, usec: UInt64) {
        self.sec = sec
        self.usec = usec
    }
}

/// Cross-platform process-tree primitives shared by the agent scanner (KouenCore) and the PTY
/// layer (KouenDaemonCore). Darwin uses libproc (`proc_listpids`/`proc_pidinfo`); Linux reads
/// `/proc`. Kept in one place so the two callers can't drift apart.
public enum ProcessScan {
    /// Every live PID on the system.
    public static func livePIDs() -> [Int32] {
        #if canImport(Darwin)
        let count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard count > 0 else { return [] }
        let bufferCount = Int(count) / MemoryLayout<pid_t>.size
        var pids = [pid_t](repeating: 0, count: bufferCount)
        let bytes = proc_listpids(
            UInt32(PROC_ALL_PIDS), 0, &pids, Int32(MemoryLayout<pid_t>.size * bufferCount))
        let actual = Int(bytes) / MemoryLayout<pid_t>.size
        return Array(pids.prefix(actual).filter { $0 > 0 }).map { Int32($0) }
        #else
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return [] }
        return entries.compactMap { Int32($0) }.filter { $0 > 0 }
        #endif
    }

    /// Parent PID and start-time token for `pid` in a single syscall/read, or `nil` when unavailable.
    public static func processInfo(_ pid: Int32) -> (ppid: Int32, startToken: ProcessStartToken)? {
        guard pid > 0 else { return nil }
        #if canImport(Darwin)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard bytes == size else { return nil }
        return (
            ppid: Int32(info.pbi_ppid),
            startToken: ProcessStartToken(sec: UInt64(info.pbi_start_tvsec), usec: UInt64(info.pbi_start_tvusec))
        )
        #else
        // /proc/<pid>/stat: "pid (comm) state ppid ... starttime ..."; comm can contain spaces/parens,
        // so split after the last ')'. Fields after ')': [0]=state, [1]=ppid, ..., [19]=starttime.
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...]
            .split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 20,
              let ppid = Int32(fields[1]),
              let ticks = UInt64(fields[19]) else { return nil }
        return (ppid: ppid, startToken: ProcessStartToken(sec: ticks, usec: 0))
        #endif
    }

    /// Start-time identity of `pid`, or `nil` when the process has exited / cannot be inspected.
    public static func startToken(for pid: Int32) -> ProcessStartToken? {
        processInfo(pid)?.startToken
    }

    /// Parent PID of `pid`, or 0 when it can't be determined.
    public static func parentPID(_ pid: Int32) -> Int32 {
        processInfo(pid)?.ppid ?? 0
    }

    /// Snapshot all descendant processes of `rootPID` (excluding `rootPID` itself) in bottom-up
    /// order (deepest children first) along with each process's start-time token.
    public static func descendantTreeBottomUp(
        rootedAt rootPID: Int32
    ) -> [(pid: Int32, startToken: ProcessStartToken)] {
        guard rootPID > 1 else { return [] }
        var childrenByParent: [Int32: [Int32]] = [:]
        var tokens: [Int32: ProcessStartToken] = [:]
        for pid in livePIDs() where pid > 1 {
            guard let info = processInfo(pid) else { continue }
            tokens[pid] = info.startToken
            if info.ppid > 1 {
                childrenByParent[info.ppid, default: []].append(pid)
            }
        }

        var result: [(pid: Int32, startToken: ProcessStartToken)] = []
        var visited: Set<Int32> = [rootPID]

        func visit(_ parent: Int32) {
            for child in childrenByParent[parent] ?? [] where visited.insert(child).inserted {
                visit(child)
                if let token = tokens[child] {
                    result.append((pid: child, startToken: token))
                }
            }
        }

        visit(rootPID)
        return result
    }

    /// Snapshot all live processes owned by the current user whose environment contains `marker`
    /// (e.g. `"KOUEN_SURFACE=<id>"`), excluding `pid <= 1`, the current process, and `excludingPIDs`.
    public static func processesWithEnvironmentMarker(
        _ marker: String,
        excludingPIDs: Set<Int32> = []
    ) -> [(pid: Int32, startToken: ProcessStartToken)] {
        guard !marker.isEmpty else { return [] }
        let selfPID = getpid()
        let currentUID = getuid()
        var result: [(pid: Int32, startToken: ProcessStartToken)] = []
        for pid in livePIDs() where pid > 1 && pid != selfPID && !excludingPIDs.contains(pid) {
            #if canImport(Darwin)
            var info = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize,
                  info.pbi_uid == currentUID,
                  processHasEnvironmentMarker(pid: pid, marker: marker) else {
                continue
            }
            let token = ProcessStartToken(
                sec: UInt64(info.pbi_start_tvsec),
                usec: UInt64(info.pbi_start_tvusec)
            )
            result.append((pid: pid, startToken: token))
            #else
            guard let info = processInfo(pid),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/environ")),
                  let markerData = marker.data(using: .utf8),
                  data.split(separator: 0).contains(where: { $0 == markerData }) else {
                continue
            }
            result.append((pid: pid, startToken: info.startToken))
            #endif
        }
        return result
    }

    #if canImport(Darwin)
    private static let maxArgSize: Int = {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var argmax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctl(&mib, 2, &argmax, &size, nil, 0) == 0, argmax > 0 {
            return Int(argmax)
        }
        return 262_144
    }()

    private static func processHasEnvironmentMarker(pid: Int32, marker: String) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = maxArgSize
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return false
        }

        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc >= 0 else { return false }

        var offset = MemoryLayout<Int32>.size
        // Skip exec_path and any trailing NUL padding before argv[0].
        while offset < size && buffer[offset] != 0 { offset += 1 }
        while offset < size && buffer[offset] == 0 { offset += 1 }

        // Skip argv[0..<argc].
        for _ in 0..<argc {
            while offset < size && buffer[offset] != 0 { offset += 1 }
            offset += 1
            if offset >= size { return false }
        }

        let markerBytes = Array(marker.utf8)
        while offset < size {
            if buffer[offset] == 0 {
                offset += 1
                continue
            }
            var end = offset
            while end < size && buffer[end] != 0 { end += 1 }
            if end - offset == markerBytes.count && buffer[offset..<end].elementsEqual(markerBytes) {
                return true
            }
            offset = end + 1
        }
        return false
    }
    #endif
}
