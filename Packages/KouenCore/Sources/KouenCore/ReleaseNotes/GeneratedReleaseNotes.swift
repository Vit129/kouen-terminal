// Generated from the CHANGELOG.md [4.24.5] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.24.5",
        changelogDigest: "6ad03b66b647f133",
        sections: [
            Section(title: "Changed", items: [
                "Speed up VT parser and screen hot paths (1d1dd25)",
                "Second pass on print/scroll/decode hot paths (9f65867)",
            ]),
        ]
    )
}
