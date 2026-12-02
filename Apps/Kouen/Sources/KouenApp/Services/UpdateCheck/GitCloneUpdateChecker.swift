import Foundation
import KouenCore

/// Checks this build's git checkout for a newer semver `v*` release tag on `origin`
/// compared to `KouenVersion.short`, and on a clean `main` checkout offers to `git pull`
/// and rebuild via `make install-graceful`.
///
/// Note: The repo-root `version.json` file is no longer read by this checker; it is kept
/// only as a one-time bridge so pre-tag-compare installs update once to this code.
///
/// Kouen is built locally from the user's clone, so the checkout that produced this binary
/// is findable via `#filePath`, a compile-time literal captured right here.
enum GitCloneUpdateChecker {
    static var currentVersion: String { KouenVersion.short }

    private static let fetchTimeout: TimeInterval = 10.0
    private static let sourceFileDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
    private static let gitExecutableURL = URL(fileURLWithPath: "/usr/bin/git")
    private static let makeExecutableURL = URL(fileURLWithPath: "/usr/bin/make")

    private static var dismissFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/kouen-terminal/update-dismissed")
    }

    struct CheckResult: Sendable {
        let gitRoot: String
        let currentVersion: String
        let remoteVersion: String
        let dismissedVersion: String?
        let dirty: Bool
        /// Auto-install only fast-forwards `main`; a checkout on another branch is someone's dev work.
        let onMain: Bool
    }

    private static let lastCheckKey = "KouenLastGitCloneUpdateCheckDate"
    private static let checkInterval: TimeInterval = 86400 // 24 hours

    /// Best-effort, non-blocking: never throws to the caller, never touches the UI itself — the
    /// caller (`AppDelegate`) decides what to show. Returns `nil` whenever there's nothing to do:
    /// not a git checkout, fetch failed, or already current.
    static func check(force: Bool = false) async -> CheckResult? {
        let lastCheck = UserDefaults.standard.object(forKey: lastCheckKey) as? Date
        guard AutoUpdateDecision.shouldCheckForUpdate(
            force: force,
            lastCheck: lastCheck,
            now: Date(),
            checkInterval: checkInterval
        ) else {
            return nil
        }
        defer {
            UserDefaults.standard.set(Date(), forKey: lastCheckKey)
        }
        guard let gitRoot = await Task.detached(priority: .utility, operation: { findGitRoot() }).value else {
            return nil
        }
        guard let remoteVersion = await fetchLatestRemoteVersion(gitRoot: gitRoot) else { return nil }
        guard AutoUpdateDecision.isNewerVersion(remote: remoteVersion, current: currentVersion) else { return nil }

        let dismissed = readDismissedVersion()
        let dirty = await Task.detached(priority: .utility, operation: { isWorkingTreeDirty(gitRoot: gitRoot) }).value
        let branch = await Task.detached(priority: .utility, operation: { currentBranch(gitRoot: gitRoot) }).value
        return CheckResult(
            gitRoot: gitRoot,
            currentVersion: currentVersion,
            remoteVersion: remoteVersion,
            dismissedVersion: dismissed,
            dirty: dirty,
            onMain: branch == "main"
        )
    }

    static func dismiss(version: String) {
        let url = dismissFileURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "\(version)\n".write(to: url, atomically: true, encoding: .utf8)
    }

    /// Fast-forwards the checkout to `origin/main`. `--ff-only` so it never creates a merge
    /// commit; callers only invoke it on a clean checkout of `main`.
    static func pull(gitRoot: String) async -> (success: Bool, output: String) {
        await runProcess(
            executableURL: gitExecutableURL,
            arguments: ["-C", gitRoot, "pull", "--ff-only", "origin", "main"],
            launchFailurePrefix: "Failed to launch git"
        )
    }

    /// Runs `make -C <gitRoot> install-graceful` to rebuild and gracefully restart Kouen
    /// without killing the running daemon.
    static func installUpdate(gitRoot: String) async -> (success: Bool, output: String) {
        await runProcess(
            executableURL: makeExecutableURL,
            arguments: ["-C", gitRoot, "install-graceful"],
            launchFailurePrefix: "Failed to launch make"
        )
    }

    private static func runProcess(
        executableURL: URL,
        arguments: [String],
        launchFailurePrefix: String
    ) async -> (success: Bool, output: String) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            return (false, "\(launchFailurePrefix): \(error.localizedDescription)")
        }
        // Drain both pipes concurrently, before waitUntilExit(): a `git pull` or `make`
        // build with a lot of stdout or stderr can exceed the kernel pipe buffer — reading
        // only after exit (or reading sequentially) deadlocks if the unread one fills first.
        async let stdoutDataTask = drainPipe(stdoutPipe)
        async let stderrDataTask = drainPipe(stderrPipe)
        let stdoutData = await stdoutDataTask
        let stderrData = await stderrDataTask
        process.waitUntilExit()
        let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
        let stderr = String(data: stderrData, encoding: .utf8) ?? ""
        let success = process.terminationStatus == 0
        let output = success ? stdout : (stderr.isEmpty ? stdout : stderr)
        return (success, output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Reads a pipe to EOF off the calling thread — `readDataToEndOfFile()` blocks
    /// synchronously until the write end closes, so running it directly in an async
    /// context would tie up a cooperative-pool thread for the child process's lifetime.
    private static func drainPipe(_ pipe: Pipe) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: pipe.fileHandleForReading.readDataToEndOfFile())
            }
        }
    }

    // MARK: - Private

    private static func findGitRoot() -> String? {
        let process = Process()
        process.executableURL = gitExecutableURL
        process.arguments = ["-C", sourceFileDirectory, "rev-parse", "--show-toplevel"]
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
            let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !output.isEmpty
        else { return nil }
        return output
    }

    private static func currentBranch(gitRoot: String) -> String? {
        let process = Process()
        process.executableURL = gitExecutableURL
        process.arguments = ["-C", gitRoot, "rev-parse", "--abbrev-ref", "HEAD"]
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isWorkingTreeDirty(gitRoot: String) -> Bool {
        let process = Process()
        process.executableURL = gitExecutableURL
        process.arguments = ["-C", gitRoot, "status", "--short", "--untracked-files=normal"]
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return true // unknown state: never auto-pull over it
        }
        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return true }
        let output = String(data: data, encoding: .utf8) ?? ""
        return !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func fetchLatestRemoteVersion(gitRoot: String) async -> String? {
        let result = await Task.detached(priority: .utility) {
            await ProcessRunner.runAsync(
                executable: gitExecutableURL.path,
                arguments: ["-C", gitRoot, "ls-remote", "--tags", "origin"],
                timeout: fetchTimeout
            )
        }.value
        guard result.isSuccess, !result.isTimedOut else { return nil }
        return AutoUpdateDecision.newestReleaseTag(fromLsRemoteOutput: result.stdout)?.description
    }

    private static func readDismissedVersion() -> String? {
        guard let text = try? String(contentsOf: dismissFileURL, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
