// Generated from the CHANGELOG.md [4.30.2] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.30.2",
        changelogDigest: "51aceab0b34a4171",
        sections: [
            Section(title: "Fixed", items: [
                "Pass claude rc/remote-control subcommands through",
            ]),
            Section(title: "Changed", items: [
                "Structure KouenUITests with Screen Objects and SharedFixtures (8371901)",
            ]),
            Section(title: "Documentation", items: [
                "Point pre-build guard gate at XCTest suites (c634fef)",
            ]),
            Section(title: "Fixed", items: [
                "Regenerate release notes for v4.30.1 (7f98232)",
                "Pass claude rc/remote-control subcommands through unchanged (#237) (7310a88)",
            ]),
        ]
    )
}
