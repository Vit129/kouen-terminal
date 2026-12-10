// Generated from the CHANGELOG.md [4.29.2] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.29.2",
        changelogDigest: "128c9725a04de114",
        sections: [
            Section(title: "Fixed", items: [
                "Kill agent and browser process trees on pane and session close",
            ]),
            Section(title: "Fixed", items: [
                "Kill full descendant process tree and dispose browser panes on close/quit (763fdb9)",
                "Scan KOUEN_SURFACE env marker and re-scan before SIGKILL (f774176)",
                "Keep descendant SIGKILL escalation alive after RealPty deallocates (a48257f)",
            ]),
        ]
    )
}
