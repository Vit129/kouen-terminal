// Generated from the CHANGELOG.md [4.31.4] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.31.4",
        changelogDigest: "29e445146de4a643",
        sections: [
            Section(title: "Fixed", items: [
                "Keep unsaved edits and prompt before overwriting on external disk change (a4743fc)",
                "Preserve unsaved edits per open file tab across tab switches (d70c6a3)",
                "Keep buffer dirty and block close when save fails, expand tilde path (669bf3b)",
                "Allow Cmd+S to save in every vi mode (74cac19)",
                "Compute UTF-16 LSP line and column via shared helper (938c005)",
                "Refresh DiffPaneView on diffText change and check daemon response (8ac93d8)",
                "Never keep or save one file's text as another's while a file loads (b111e03)",
                "Close daemon descriptors in spawned pane shells (65df8b2)",
                "Release stuck automation lock after startup grace (c7a6fbc)",
                "Run worktree cleanup off lock on exit and hooks (ab50f30)",
                "Verify daemon.pid belongs to KouenDaemon (c6634c4)",
                "Pick most recent resizer for window-size latest (e39f455)",
                "Rebuild cached tab when browser panes, closed panes, or zoom change (5909bfa)",
                "Register background-tab browser panes immediately and reuse on open (7c1e9be)",
                "Rebuild surfaceIndex after local browser pane changes (4aca59c)",
                "Allow user-opened local html files via loadFileURL while blocking other file routes (788b0df)",
                "Reload requested url when retrying or reloading an uncommitted browser page (5c6731c)",
                "Auto-close agent browser panes using per-surface paneAgents (3e38a5e)",
                "Tear down element picker on old browser tab before switching (5c35106)",
                "Keep keyboard focus on existing pane when attaching another split pane (7565606)",
                "Allow section links in local pages and drop panes of closed tabs (2b215bf)",
                "Quote shell paths and refuse control characters from file tree and cd actions (d5a7018)",
                "Close other sessions instead of only active session tabs in Close Other Tabs (270c21c)",
                "Wire tab rename prompt and display user-set tab titles (81cfb3b)",
                "Correct swapped Split Right and Split Down directions in tab menu (fbd94e4)",
                "Refresh expanded and cached collapsed folders on hidden-item toggle (b750c29)",
                "Update keyboard visiblePaths on file tree expand, collapse, and child load (fdc3760)",
                "Group sessions under symlink-registered projects using memoized identity (21f05e6)",
                "Refresh file tree branch chip after switching branch in pinned repo (f4918f8)",
                "Update file tree root on metadata-only cwd change across repos on same branch (697eb7f)",
                "Ask before closing other tabs and keep file tree updates in order (3664fe0)",
            ]),
        ]
    )
}
