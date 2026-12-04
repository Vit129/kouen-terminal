#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import KouenCore

/// Appends timestamped lines to `daemon.log` (with 4 MiB rotation to `daemon.log.1`)
/// and optionally duplicates to `stderr` when `stderr` is not already redirected to
/// the same log file (e.g. interactive terminal runs).
public final class DaemonLogger: @unchecked Sendable {
    public static let shared = DaemonLogger(
        logURLProvider: { KouenPaths.daemonLogURL },
        ensureDirectories: { try KouenPaths.ensureDirectories() },
        stderrFile: kouenStderr
    )

    private let queue = DispatchQueue(label: "com.vit129.kouen.daemonLog")
    private let logURLProvider: @Sendable () -> URL
    private let ensureDirectories: @Sendable () throws -> Void
    private let stderrFile: UnsafeMutablePointer<FILE>?
    private let maxBytes: Int
    /// Latched once `stderrFile` is observed to share `(st_dev, st_ino)` with the log file
    /// (e.g. launchd `StandardErrorPath` / systemd `StandardError=append:`). Must stay latched
    /// across log rotation, because `stderr` continues pointing at the rotated inode.
    private var stderrIsRedirectedToLogFile = false

    public init(
        logURLProvider: @escaping @Sendable () -> URL,
        ensureDirectories: @escaping @Sendable () throws -> Void = {},
        stderrFile: UnsafeMutablePointer<FILE>? = kouenStderr,
        maxBytes: Int = 4 * 1024 * 1024
    ) {
        self.logURLProvider = logURLProvider
        self.ensureDirectories = ensureDirectories
        self.stderrFile = stderrFile
        self.maxBytes = maxBytes
    }

    public func log(_ message: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date())) pid=\(getpid())] \(message)\n"
        queue.sync {
            let url = logURLProvider()
            try? ensureDirectories()
            if !stderrIsRedirectedToLogFile, let stderrFile {
                var fdStat = stat()
                var pathStat = stat()
                if fstat(fileno(stderrFile), &fdStat) == 0,
                   stat(url.path, &pathStat) == 0,
                   fdStat.st_dev == pathStat.st_dev,
                   fdStat.st_ino == pathStat.st_ino {
                    stderrIsRedirectedToLogFile = true
                }
            }
            if !stderrIsRedirectedToLogFile, let stderrFile {
                fputs(line, stderrFile)
                fflush(stderrFile)
            }
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            if size > maxBytes {
                let rotated = url.deletingLastPathComponent().appendingPathComponent("daemon.log.1")
                try? FileManager.default.removeItem(at: rotated)
                try? FileManager.default.moveItem(at: url, to: rotated)
            }
            if let data = line.data(using: .utf8) {
                if let handle = try? FileHandle(forWritingTo: url) {
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                    try? handle.close()
                } else {
                    try? data.write(to: url)
                }
            }
        }
    }
}
