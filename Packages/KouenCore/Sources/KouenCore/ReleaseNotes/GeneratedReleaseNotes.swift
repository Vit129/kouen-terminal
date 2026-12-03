// Generated from the CHANGELOG.md [4.27.4] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.27.4",
        changelogDigest: "203ac5da0df1f6b4",
        sections: [
            Section(title: "Added", items: [
                "Display per-provider agent quota indicator (aa4e40c)",
                "Show per-session agent CPU and memory usage (126a4a3)",
            ]),
            Section(title: "Fixed", items: [
                "Sort proc-stats pids so polls are deterministic (14e336a)",
            ]),
        ]
    )
}
