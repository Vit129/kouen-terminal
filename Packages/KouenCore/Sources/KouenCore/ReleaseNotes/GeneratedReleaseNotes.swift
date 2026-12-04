// Generated from the CHANGELOG.md [4.28.2] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.28.2",
        changelogDigest: "057c354729b6200e",
        sections: [
            Section(title: "Added", items: [
                "Default workspace and add --attach to new-tab and new-session (8ff9982)",
            ]),
            Section(title: "Documentation", items: [
                "Document mobile workflow and setup (Termius, Claude, Antigravity, Codex) (a27615a)",
            ]),
            Section(title: "Fixed", items: [
                "Stop commit scripts sweeping stray untracked files into commits (072469f)",
                "Skip stderr echo when stderr is redirected to daemon.log (85ca8a2)",
            ]),
        ]
    )
}
