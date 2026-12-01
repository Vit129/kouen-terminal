// Generated from the CHANGELOG.md [4.25.1] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.25.1",
        changelogDigest: "44d609d0fec262cd",
        sections: [
            Section(title: "Added", items: [
                "Link video, audio and OpenDocument files and preview them in Quick Look (254c0cf)",
                "Schedule and options wire types (6b260d2)",
                "Cron parser and next-run calculation (1cdfb8a)",
                "Schedule draft with typed-time and cron validation (cea9570)",
                "Persist schedule and options with legacy migration (ff1b546)",
                "Workspace mode and base branch fields (df7840c)",
                "Model and effort flags in launch command (b7f46ab)",
                "Launch capability queries for model and effort (072452e)",
                "Precheck shell runner with timeout (94fb647)",
                "Precheck skip, schedule presets and model/effort in daemon (5e3196e)",
                "Run jobs in a fresh git worktree off a base branch (6091b42)",
                "Schedule, precheck, model and effort for automation tools (615c3b5)",
                "Workspace mode and base branch for automation tools (676b940)",
                "Schedule presets, precheck, model and effort in the new job form (dfe03d3)",
                "Project, worktree/base-branch and agent/model/effort pickers in the job form (38ed1de)",
                "Grace window pure logic and wire fields (c0ed6d0)",
                "Skip missed runs beyond the grace window (c7cb8fc)",
                "Enforce automation grace window on scheduler ticks (5cad21b)",
                "GraceSeconds argument for automation tools (cc67fad)",
                "Grace window picker and Missed badge for automations (bf4a9e1)",
                "Pure logic for the new-tab agent picker (9abe24c)",
                "Launch an agent tab with optional worktree and follow-up prompt (2291c47)",
                "Agent picker popover view (fb21b5d)",
                "Chevron and option-click open the agent picker from the tab bar (54e268a)",
                "New Agent Session menu item with Cmd+Option+T (4b8c0c7)",
                "Auto-update git-clone installs via install-graceful (#183) (cbc1118)",
            ]),
            Section(title: "Changed", items: [
                "Remove experience Mode picker, prefix is an on/off toggle (1d9bab2)",
                "Drop mode-driven session persistence, migrate Plain users once (7962c43)",
                "Remove ExperienceMode, prefix is a plain on/off defaulting to off (82c8cfb)",
            ]),
            Section(title: "Documentation", items: [
                "Replace experience modes with a single behavior description (680b25e)",
            ]),
            Section(title: "Fixed", items: [
                "List an uncommitted change under the new version in the changelog (f6ffa42)",
                "Stop underlining Thai prose with a slash and stale link dots while scrolling (993019d)",
                "Only link a relative slash path when its file has a known extension (bb859cf)",
                "Kouen-cli copy-mode now reaches the app (1aa3089)",
                "Agent picker launches the agent, live model lists, worktree timeout (#182) (19524b9)",
            ]),
        ]
    )
}
