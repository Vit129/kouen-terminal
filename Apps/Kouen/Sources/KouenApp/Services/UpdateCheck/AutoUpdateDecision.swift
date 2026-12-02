import Foundation

/// Strict `MAJOR.MINOR.PATCH` semantic version for release tag comparison.
struct SemVer: Equatable, Comparable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    var description: String {
        "\(major).\(minor).\(patch)"
    }

    init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses a strict `MAJOR.MINOR.PATCH` release version, optionally prefixed with a single `v`.
    /// Rejects prereleases (`-alpha`, `-rc.1`), build metadata (`+123`), missing/extra components,
    /// leading zeroes (other than `0`), and non-ASCII digits.
    init?(_ raw: String) {
        let stripped = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
        self.init(numericOnly: stripped)
    }

    /// Parses `MAJOR.MINOR.PATCH` without accepting a leading `v`.
    init?(numericOnly raw: String) {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(3)
        for part in parts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(part.count > 1 && part.first == "0"),
                  let value = Int(part)
            else {
                return nil
            }
            nums.append(value)
        }
        self.major = nums[0]
        self.minor = nums[1]
        self.patch = nums[2]
    }

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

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

    /// Parses a git ref from `git ls-remote --tags origin` (e.g. `refs/tags/v4.25.1`).
    /// Ignores peeled annotated-tag refs (`^{}`), non-`v*` tags, prereleases, and malformed tags.
    static func parseReleaseTag(_ ref: String) -> SemVer? {
        guard !ref.hasSuffix("^{}") else { return nil }
        let prefix = "refs/tags/v"
        guard ref.hasPrefix(prefix) else { return nil }
        return SemVer(numericOnly: String(ref.dropFirst(prefix.count)))
    }

    /// Parses `git ls-remote --tags origin` stdout and returns the highest valid semver `v*` tag.
    static func newestReleaseTag(fromLsRemoteOutput output: String) -> SemVer? {
        var highest: SemVer?
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let fields = rawLine.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard fields.count >= 2 else { continue }
            guard let version = parseReleaseTag(String(fields[1])) else { continue }
            if let current = highest {
                if version > current {
                    highest = version
                }
            } else {
                highest = version
            }
        }
        return highest
    }

    /// Returns `true` when `remote` is strictly newer than `current` using semver comparison.
    static func isNewerVersion(remote: String, current: String) -> Bool {
        guard let remoteVer = SemVer(remote), let currentVer = SemVer(current) else {
            return false
        }
        return remoteVer > currentVer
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
        currentVersion: String,
        remoteVersion: String,
        dismissedVersion: String?,
        isDirty: Bool,
        isOnMain: Bool,
        autoInstallEnabled: Bool,
        force: Bool
    ) -> Action {
        guard let remoteVer = SemVer(remoteVersion),
              let currentVer = SemVer(currentVersion),
              remoteVer > currentVer
        else {
            return .none
        }
        if !force,
           let dismissedVersion,
           let dismissedVer = SemVer(dismissedVersion),
           dismissedVer >= remoteVer
        {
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
