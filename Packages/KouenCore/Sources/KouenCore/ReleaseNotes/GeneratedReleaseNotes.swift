// Generated from the CHANGELOG.md [4.29.0] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.29.0",
        changelogDigest: "dc0a33b2acd3f48c",
        sections: [
            Section(title: "Added", items: [
                "Discover agent effort levels from the CLIs so new efforts need no Kouen release (d33cef4)",
            ]),
            Section(title: "Fixed", items: [
                "Harden session restore and handle expired AI sessions (0d33794)",
                "Harden session restore and handle expired AI sessions (release v4.28.4) (4734aea)",
                "Handle unreadable antigravity DB, close probe pipe, clear exit code on bare 133;D (aabcd80)",
                "Quote kouenErrors path before running the shell command (1590520)",
                "Hold store lock across encode+write and log write failures (c5381bd)",
                "Add advisory flock to settings/options IO and keep load side-effect free (bab4a79)",
                "Harden automation runner origin errors, overlap guard, and worktree cleanup (50d5355)",
                "Move isDirtyCached git status check outside SurfaceRegistry lock (673773b)",
                "Stop remote control, harness, and precheck queue in reverse order on daemon stop (2489a6b)",
                "Mark structured swarm worker failed when spawn or poll loses run (1e0c9a1)",
                "Close prior automation session before second run in reuse test (4909618)",
                "Re-check isShuttingDown before spawning automation after off-lock work (4eb89ef)",
                "Guard AgentRemoteControlDaemonService spawnDaemon against stop() race (c453716)",
                "Run Now on a disabled worktree automation runs, as it does without a worktree (a60aa58)",
                "Daemon-error toast no longer crashes when no NSApplication exists (5780399)",
                "Gate kouenSpawnAgent, kouenTask{Create,Update,Delete}, and openDiffReview in ToolPolicy (5e762f5)",
                "JSON-encode elementID in kouenBrowserInteract JS instead of hand-escaping (5825dd8)",
                "Gate browser cookies/storage/network in ToolPolicy and scope/redact cookies (6c0c499)",
                "Restrict BrowserPaneView.navigate to http, https, and about:blank (93866a3)",
                "Restrict readFile and listDirectory to session workspace roots (22556fe)",
                "Validate WorktreeManager sessionID/refs and pass -- to git (16441ab)",
                "Close log FileHandle in ProjectConfig.launchSetupScript (37a69e3)",
                "Restrict kouenGrep path to session workspace roots (7c96842)",
                "Gate createTab and add WKNavigationDelegate policy check (ecc5673)",
                "Enforce isSecure and RFC 6265 path-match in filterCookies (20afea1)",
                "Allow safe subframe schemes and suppress banner on subframe blocks (ea5c879)",
                "Resolve relative paths in readFile and listDirectory against session CWD (6b684f4)",
                "Reject disallowed URL schemes before opening browser pane (f45b44a)",
                "A blocked URL keeps the current tab instead of opening an empty one (76ac903)",
                "KouenGrep falls back to grep only without rg, and never follows symlinks (265a870)",
                "Guard Darwin import and proc_pidinfo for Linux (7f41658)",
                "Use fflush(nil) in ProjectCommandTests for Linux Swift 6 (0bea96c)",
            ]),
        ]
    )
}
