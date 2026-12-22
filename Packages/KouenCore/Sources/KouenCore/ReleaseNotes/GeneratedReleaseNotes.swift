// Generated from the CHANGELOG.md [4.30.10] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.30.10",
        changelogDigest: "a775305f92594274",
        sections: [
            Section(title: "Added", items: [
                "Run claude rc and idle agy again after a daemon restart (1ef4d01)",
            ]),
            Section(title: "Fixed", items: [
                "Keep test runs out of the user's real Kouen home (82c49f0)",
                "Put a closed Mac to sleep when the battery or heat guard trips (50e3590)",
                "Resume work with the lid closed once a hot Mac has cooled (96a6316)",
                "Put the pane buttons back in the corner, clear of app close buttons (f614182)",
            ]),
        ]
    )
}
