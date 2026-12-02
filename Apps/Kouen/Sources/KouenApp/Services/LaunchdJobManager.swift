import Foundation
import KouenCore

enum LaunchdJobError: Error, Equatable, LocalizedError {
    case notOwned
    case alreadyExists
    case unsupportedAgent
    case launchctlFailed

    var errorDescription: String? {
        switch self {
        case .notOwned: return "Not a Kouen-owned launchd job"
        case .alreadyExists: return "A launchd job with this label already exists"
        case .unsupportedAgent: return "This agent has no headless mode"
        case .launchctlFailed: return "launchctl could not load the job"
        }
    }
}

/// Installs, runs and removes Kouen-owned LaunchAgents (`dev.kouen.job.*`) only.
/// Every path is built from the validated label, never from caller input.
struct LaunchdJobManager: Sendable {
    var launchAgentsDir: URL
    var supportDir: URL
    var logDir: URL
    var uid: uid_t
    var run: @Sendable ([String]) -> Bool

    init(
        launchAgentsDir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true),
        supportDir: URL = KouenPaths.applicationSupport.appendingPathComponent("launchd-jobs", isDirectory: true),
        logDir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Kouen/jobs", isDirectory: true),
        uid: uid_t = getuid(),
        run: @escaping @Sendable ([String]) -> Bool = { args in
            ProcessRunner.run(executable: "/bin/launchctl", arguments: args).isSuccess
        }
    ) {
        self.launchAgentsDir = launchAgentsDir
        self.supportDir = supportDir
        self.logDir = logDir
        self.uid = uid
        self.run = run
    }

    private func plistURL(_ label: String) -> URL { launchAgentsDir.appendingPathComponent("\(label).plist") }
    private func scriptURL(_ label: String) -> URL { supportDir.appendingPathComponent("\(label).sh") }
    private func promptURL(_ label: String) -> URL { supportDir.appendingPathComponent("\(label).prompt") }
    private func runNowURL(_ label: String) -> URL { supportDir.appendingPathComponent("\(label).runnow") }
    private func logURL(_ label: String) -> URL { logDir.appendingPathComponent("\(label).log") }

    func install(_ spec: LaunchdJobSpec) throws {
        guard LaunchdJobSpec.isKouenOwnedLabel(spec.label) else { throw LaunchdJobError.notOwned }
        let fm = FileManager.default
        let plist = plistURL(spec.label)
        guard !fm.fileExists(atPath: plist.path) else { throw LaunchdJobError.alreadyExists }
        guard let script = LaunchdJobFiles.script(
            for: spec, promptFile: promptURL(spec.label).path, runNowFile: runNowURL(spec.label).path
        ) else { throw LaunchdJobError.unsupportedAgent }

        try fm.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: logDir, withIntermediateDirectories: true)

        let written = [scriptURL(spec.label), promptURL(spec.label), plist]
        do {
            try Data(script.utf8).write(to: scriptURL(spec.label))
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL(spec.label).path)
            try Data(spec.prompt.utf8).write(to: promptURL(spec.label))
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: promptURL(spec.label).path)
            try LaunchdJobFiles.plist(for: spec, scriptPath: scriptURL(spec.label).path, logPath: logURL(spec.label).path)
                .write(to: plist)
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plist.path)
            guard run(["bootstrap", "gui/\(uid)", plist.path]) else { throw LaunchdJobError.launchctlFailed }
        } catch {
            // Never leave a half-installed job.
            for url in written { try? fm.removeItem(at: url) }
            throw error
        }
    }

    func runNow(label: String) throws {
        guard LaunchdJobSpec.isKouenOwnedLabel(label) else { throw LaunchdJobError.notOwned }
        // The sentinel makes the script skip its precheck.
        try Data().write(to: runNowURL(label))
        guard run(["kickstart", "-k", "gui/\(uid)/\(label)"]) else { throw LaunchdJobError.launchctlFailed }
    }

    func remove(label: String) throws {
        guard LaunchdJobSpec.isKouenOwnedLabel(label), isOwned(plistURL: plistURL(label), expectedLabel: label) else {
            throw LaunchdJobError.notOwned
        }
        // A non-zero status is ignored: the job may not be loaded.
        _ = run(["bootout", "gui/\(uid)/\(label)"])
        let fm = FileManager.default
        for url in [plistURL(label), scriptURL(label), promptURL(label), runNowURL(label)] {
            try? fm.removeItem(at: url)
        }
    }

    /// True when `plistPath` is a regular file (not a symlink) whose own `Label` is Kouen-owned.
    func isOwned(plistPath: String) -> Bool {
        let url = URL(fileURLWithPath: plistPath)
        let label = url.deletingPathExtension().lastPathComponent
        return LaunchdJobSpec.isKouenOwnedLabel(label) && isOwned(plistURL: url, expectedLabel: label)
    }

    private func isOwned(plistURL url: URL, expectedLabel: String) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values?.isSymbolicLink == false, values?.isRegularFile == true,
              let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              dict["Label"] as? String == expectedLabel
        else { return false }
        return true
    }
}
