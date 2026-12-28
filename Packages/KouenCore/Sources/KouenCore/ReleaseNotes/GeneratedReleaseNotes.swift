// Generated from the CHANGELOG.md [4.31.2] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.31.2",
        changelogDigest: "f217f6ad14513c8b",
        sections: [
            Section(title: "Added", items: [
                "Add element provenance, CSS diff, and scoped agent routing to Design Mode (1379b2b)",
                "Integrate cross-frame DOM element picker into Page Comments (b3a7d32)",
            ]),
            Section(title: "Changed", items: [
                "Fix zero-bounds 1-col resize and review/preview/comment hot paths (9056a44)",
            ]),
            Section(title: "Fixed", items: [
                "Scope document and browser review targets to owning tab, session, or project (3efacfc)",
                "Resolve data-loss, LSP offset, git timeout, watcher, and sync bugs (b553c93)",
                "Harden automation overlap/readiness, FTS batch, subfolder watch, and minCols (be7a1e9)",
                "Stop layout magnification bounce causing web-DOM jitter (5373c13)",
            ]),
        ]
    )
}
