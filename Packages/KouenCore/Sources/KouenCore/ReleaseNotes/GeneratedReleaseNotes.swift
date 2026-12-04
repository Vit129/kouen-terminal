// Generated from the CHANGELOG.md [4.28.1] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.28.1",
        changelogDigest: "1d88d076ffede7a3",
        sections: [
            Section(title: "Added", items: [
                "Pick a worktree when splitting a pane (24cf640)",
            ]),
            Section(title: "Documentation", items: [
                "Document first-restart layout inheritance after daemon upgrade (f7dc371)",
                "Cap release cadence and require live check before next release (ddeed34)",
                "Gate 500+ line features behind flag or personal branch (86f0c30)",
                "Require regression test first in high-churn areas (8e785ff)",
            ]),
            Section(title: "Fixed", items: [
                "Installed-only hand off, cd in copied resume command, remove Open in App, agent icons in quota pills (b1fcb32)",
                "Log one line per restored pane with its recovery decision (753b2b5)",
                "Roll back the version bump when the commit subject cites another version (937e73e)",
            ]),
        ]
    )
}
