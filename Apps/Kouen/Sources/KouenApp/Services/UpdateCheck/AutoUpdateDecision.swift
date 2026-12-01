import Foundation

/// Pure decision logic for auto-update checks and installation.
///
/// Kept free of UI, process execution, networking, and `UserDefaults` so it can be
/// unit-tested deterministically.
enum AutoUpdateDecision {
    enum Action: Equatable, Sendable {
        case none
        case notifyDirtyWorkingTree
        /// The clone is on a branch other than `main`: tell the user, never pull into it.
        case notifyNotOnMain
        case autoInstall
        case promptUser
    }

    /// Returns `true` when `remote` is strictly newer than `current`.
    static func isNewerVersion(remote: Int, current: Int) -> Bool {
        remote > current
    }

    /// Returns `true` when an update check should run given `force`, the last check date,
    /// current time, and throttle interval.
    static func shouldCheckForUpdate(
        force: Bool,
        lastCheck: Date?,
        now: Date,
        checkInterval: TimeInterval
    ) -> Bool {
        if force {
            return true
        }
        guard let lastCheck else {
            return true
        }
        return now.timeIntervalSince(lastCheck) >= checkInterval
    }

    /// Decides what action to take for a detected remote version.
    static func decideAction(
        currentVersion: Int,
        remoteVersion: Int,
        dismissedVersion: Int?,
        isDirty: Bool,
        isOnMain: Bool,
        autoInstallEnabled: Bool,
        force: Bool
    ) -> Action {
        guard isNewerVersion(remote: remoteVersion, current: currentVersion) else {
            return .none
        }
        if !force, let dismissedVersion, dismissedVersion >= remoteVersion {
            return .none
        }
        if isDirty {
            return .notifyDirtyWorkingTree
        }
        if !isOnMain {
            return .notifyNotOnMain
        }
        return autoInstallEnabled ? .autoInstall : .promptUser
    }
}
