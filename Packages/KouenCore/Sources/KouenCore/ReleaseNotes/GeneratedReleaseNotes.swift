// Generated from the CHANGELOG.md [4.30.0] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.30.0",
        changelogDigest: "edcf8244775cde48",
        sections: [
            Section(title: "Added", items: [
                "Teleport cloud sessions started from phone or claude.ai (bf0b5af)",
                "Teleport a cloud session into a chosen recent project (3bfcf13)",
            ]),
            Section(title: "Documentation", items: [
                "Confirm the live daemon with kouen-cli version --json (7df74d2)",
                "Drop Termius SSH workflow from mobile docs (da52246)",
            ]),
        ]
    )
}
