// Generated from the CHANGELOG.md [4.32.1] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.32.1",
        changelogDigest: "3a67bd40d50b6df8",
        sections: [
            Section(title: "Added", items: [
                "Reopen up to ten closed sessions, one per press (45b3846)",
                "Resume the running agent when a closed session is reopened (326827a)",
            ]),
            Section(title: "Fixed", items: [
                "Move Reopen Closed Tab to Cmd+Ctrl+T (785e84d)",
                "Attach to a background Claude session by its short id (d773b1e)",
                "Stop the launch crash when an image, PDF or Office file is restored (8ad455f)",
            ]),
        ]
    )
}
