// Generated from the CHANGELOG.md [4.30.8] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.30.8",
        changelogDigest: "8874c88209fb5b40",
        sections: [
            Section(title: "Fixed", items: [
                "List Claude models from the CLI so pickers show the account's newest ones (4513cac)",
                "Refuse Kitty file media and allow re-placing virtual images (6b4cdf0)",
                "Stop SIGPIPE from killing the app on lid close (803f31e)",
                "Keep a running daemon's file so the sleep helper accepts it (32ca6d3)",
            ]),
        ]
    )
}
