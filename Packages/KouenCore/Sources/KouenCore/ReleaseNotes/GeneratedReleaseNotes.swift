// Generated from the CHANGELOG.md [4.31.3] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.31.3",
        changelogDigest: "24d053d8dfb5abe7",
        sections: [
            Section(title: "Changed", items: [
                "Eliminate redundant awake probes, settings loads, chrome redraws, and sidebar FS calls (2dd494a)",
            ]),
            Section(title: "Fixed", items: [
                "Resolve 4 v4.31.2 review defects and add missing regression tests (c6cd14c)",
                "Plug proven surface-state retention and cap VS Code session loads (1c4fbe7)",
                "Repaint chrome on custom colors and keep lease state between helper probes (919435e)",
                "Repaint chrome immediately when settings colors change (ef543a0)",
                "Repaint chrome when agent colors change (b0bce51)",
                "Refresh awake status only on full snapshots (f7d2af0)",
            ]),
        ]
    )
}
