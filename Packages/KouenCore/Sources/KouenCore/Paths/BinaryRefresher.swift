import Foundation

/// Copies/refreshes the installed `kouen-cli` / `KouenDaemon` binaries under the Kouen
/// home (`bin/`). App updates replace the copies inside Kouen.app but the LaunchAgent and the
/// user's PATH point at these installed ones — without a refresh they go stale and daemon-side
/// fixes silently never ship (issue #60).
///
/// Replacement is remove-then-copy, never overwrite-in-place: the kernel caches code signatures
/// by vnode, so rewriting the same inode gets the next daemon launch killed with
/// `OS_REASON_CODESIGNING`. Deleting first puts the copy on a fresh inode. The daemon is moved
/// aside instead of deleted, see `clearForReplacement`.
public enum BinaryRefresher {
    public static var binDirectory: URL {
        KouenPaths.applicationSupport.appendingPathComponent("bin", isDirectory: true)
    }

    private static let retiredDirectoryName = "previous"

    public static var installedCLIPath: URL {
        binDirectory.appendingPathComponent("kouen-cli")
    }

    public static var installedDaemonPath: URL {
        binDirectory.appendingPathComponent("KouenDaemon")
    }

    /// Copy `source` → `destination` (remove-then-copy) and mark it executable. Also used for
    /// the install-in-place case (source == destination), which only needs the chmod.
    public static func copyExecutable(from source: URL, to destination: URL) throws {
        if source.standardizedFileURL.path != destination.standardizedFileURL.path {
            try clearForReplacement(destination)
            try FileManager.default.copyItem(at: source, to: destination)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
    }

    /// Make way for a new file at `destination`. An installed daemon may still be running, and
    /// the sleep helper validates it against its file on disk, so that file moves to
    /// `previous/<unique>/KouenDaemon` (same name: callers identify the daemon by it). Anything
    /// else is deleted. `Scripts/install-graceful.sh` (`replace_daemon_binary`) does the same.
    public static func clearForReplacement(_ destination: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: destination.path) else { return }
        guard destination.lastPathComponent == installedDaemonPath.lastPathComponent else {
            try fm.removeItem(at: destination)
            return
        }
        let retired = destination.deletingLastPathComponent()
            .appendingPathComponent(retiredDirectoryName, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: retired, withIntermediateDirectories: true)
        try fm.moveItem(at: destination, to: retired.appendingPathComponent(destination.lastPathComponent))
    }

    /// Delete the daemons `clearForReplacement` kept. Only a daemon that owns the control socket
    /// may call this: then no older daemon is left running from one of those files.
    public static func purgeRetiredDaemons(in binDirectory: URL = binDirectory) {
        try? FileManager.default.removeItem(
            at: binDirectory.appendingPathComponent(retiredDirectoryName, isDirectory: true)
        )
    }

    /// Refresh `destination` from `source` only when `destination` already exists (only update
    /// what an installer previously put there — never create installs as a side effect),
    /// `source` exists, and the bytes differ. Returns true iff a copy happened.
    @discardableResult
    public static func refreshIfChanged(source: URL?, destination: URL) throws -> Bool {
        guard let source,
              FileManager.default.fileExists(atPath: source.path),
              FileManager.default.fileExists(atPath: destination.path),
              !FileManager.default.contentsEqual(atPath: source.path, andPath: destination.path)
        else { return false }
        try copyExecutable(from: source, to: destination)
        return true
    }
}
