// Generated from the CHANGELOG.md [4.31.0] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.31.0",
        changelogDigest: "5c031ea68dace962",
        sections: [
            Section(title: "Added", items: [
                "Show CSV and TSV files as a table (78dd7a0)",
                "Show part of a large file instead of refusing it (930ddad)",
                "Open a session's Claude artifacts from its pane (bdf56bc)",
                "Tag Claude sessions with where they started (51351c4)",
                "Open sessions from mobile and Claude Desktop with one click (be0454c)",
            ]),
            Section(title: "Changed", items: [
                "Keep only artifacts and changes in the pane menu (c008256)",
            ]),
            Section(title: "Documentation", items: [
                "Describe closed-lid sleep and resume, app matching and pane button placement (a1c2eab)",
                "Describe external sessions, session artifacts and file preview (1b1a223)",
                "Match the review fixes (8a476fb)",
            ]),
            Section(title: "Fixed", items: [
                "Keep in-app release notes matching the tagged CHANGELOG (762763e)",
                "Open the find bar with Cmd-F (f543c79)",
                "Search the file when Cmd-F is pressed in a rendered preview (17ff783)",
                "Keep focus, unsaved edits and text mode across reloads (97547e4)",
                "Never start a second process on a live Claude session (150905d)",
            ]),
        ]
    )
}
