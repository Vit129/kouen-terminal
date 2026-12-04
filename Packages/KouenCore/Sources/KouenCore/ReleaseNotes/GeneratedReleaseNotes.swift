// Generated from the CHANGELOG.md [4.28.3] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.28.3",
        changelogDigest: "a60de586321251d3",
        sections: [
            Section(title: "Fixed", items: [
                "Resume a shared session id in its original pane only (4e59bec)",
                "Reset resume attempts once the agent is live again (4dbe10e)",
                "Harden restart/restore (full-cycle poll, Antigravity PID SID, DaemonLauncher fallback) (0d10570)",
            ]),
        ]
    )
}
