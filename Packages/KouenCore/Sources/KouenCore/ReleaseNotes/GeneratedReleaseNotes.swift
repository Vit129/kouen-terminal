// Generated from the CHANGELOG.md [4.28.0] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.28.0",
        changelogDigest: "55ae80553446def7",
        sections: [
            Section(title: "Added", items: [
                "Move CPU/RAM to tab bar, poll all panes via IPC pid, show AI icons, resume idle agents (5fb65ae)",
                "Add preflight --check, port/env isolation, and 3-step worktree sync (35ac117)",
                "Add generic Open in External App handoff accepting target app name (c1d377f)",
                "Remove hardcoded app names, add per-pane/tab Open in App, and live-refresh history (b107f25)",
            ]),
            Section(title: "Documentation", items: [
                "Add 1-worktree-per-agent parallel team helper and Orca MCP/CLI bridge guide (8a93fff)",
            ]),
            Section(title: "Fixed", items: [
                "Use ultraThinMaterial for pinned group headers (12ea463)",
                "Daemon agent recovery and terminal protocol compatibility (e84672d)",
                "Address PR #204 review findings for parallel teams & Orca bridge (5ae85b6)",
                "Use non-blocking NSOpenPanel and add Open in App to sidebar session cards (50ae521)",
                "Address review findings 1-5 (agy draft) (3301fa7)",
            ]),
        ]
    )
}
