// Generated from the CHANGELOG.md [4.27.0] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.27.0",
        changelogDigest: "dda6b69c7f640606",
        sections: [
            Section(title: "Added", items: [
                "Thread AgentExecutionProfile through swarmSpawn IPC v18 (ff2fcb9)",
                "Add Lane B headless readiness signal and PTY routing (85f94bd)",
            ]),
            Section(title: "Changed", items: [
                "Add AgentProviderRegistry and Copilot profile enforcement (e74c88c)",
            ]),
            Section(title: "Fixed", items: [
                "Make issue/PR refs repo-aware and prevent URLDetection from hijacking filenames (9d4a8c9)",
                "Split automationJSON dict for Linux Swift type-checker (8733e2c)",
                "Clean up stray agent worktrees and safe agent/* branches (3de9bbb)",
            ]),
        ]
    )
}
