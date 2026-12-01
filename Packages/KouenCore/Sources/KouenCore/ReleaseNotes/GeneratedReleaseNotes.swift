// Generated from the CHANGELOG.md [4.24.6] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.24.6",
        changelogDigest: "aef714331062339e",
        sections: [
            Section(title: "Fixed", items: [
                "Stop CellGrid slide overrunning storage, crashing snapshot() (d06b38e)",
            ]),
        ]
    )
}
