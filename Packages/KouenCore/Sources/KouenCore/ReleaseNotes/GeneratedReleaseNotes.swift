// Generated from the CHANGELOG.md [4.27.5] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.27.5",
        changelogDigest: "d4d5b5089f82a1af",
        sections: [
            Section(title: "Added", items: [
                "Move CPU/RAM to tab bar, poll all panes via IPC pid, show AI icons, resume idle agents (5fb65ae)",
            ]),
            Section(title: "Fixed", items: [
                "Use ultraThinMaterial for pinned group headers (12ea463)",
            ]),
        ]
    )
}
