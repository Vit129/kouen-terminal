// Generated from the CHANGELOG.md [4.26.0] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.26.0",
        changelogDigest: "afecca8e1e8b7cac",
        sections: [
            Section(title: "Added", items: [
                "Launchd runner for scheduled jobs (#184) (3bf595a)",
                "Fresh/Reuse session mode for scheduled jobs (#185) (8e46c4b)",
                "Register launched Other project into matching sidebar category (3c8cff8)",
                "Fix sidebar JOBS card wrapping and redesign New Automation sheet (c198e40)",
                "Reuse picker agents/models, prefill custom cron, and add info popovers (492b31e)",
                "Allow New Folder in Browse and auto-match project category (9e8ea27)",
                "Add PR badge, checks dot, and mergePR context menu to session cards (e4b3b3b)",
                "Add per-pane agent auto-recovery matrix, throttle, and retry UI (2081f7e)",
            ]),
            Section(title: "Fixed", items: [
                "Auto-update compares the newest release tag (#186) (f5eb82e)",
                "Other project button in the agent picker responds (f5f4953)",
                "Populate Other project from sidebar Session panel (463e375)",
                "Preserve draft selection across Browse panel and tighten tab bar buttons (072a40f)",
                "Allow creating new folder in Browse panel (6a21d88)",
                "Infer sidebar category from existing projects when sourceFolder is nil (378cd9d)",
                "Disable worktree option for non-git Other project folders (9eb78aa)",
                "Filter out vendor updaters and KeepAlive daemons from LaunchAgents (ce79630)",
            ]),
        ]
    )
}
