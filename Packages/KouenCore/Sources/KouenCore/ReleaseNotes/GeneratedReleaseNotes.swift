// Generated from the CHANGELOG.md [4.31.5] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.31.5",
        changelogDigest: "7a10ebdb3cff3347",
        sections: [
            Section(title: "Added", items: [
                "Read an agent session's first prompt so its tab can be named after the task (07e3c0d)",
                "Name tabs by the agent's task so same-project tabs can be told apart (d110f9e)",
                "Put the session-first layout behind a setting so the old one stays available (3daef21)",
                "List agents that wait or failed, and answer Claude permission prompts from any tab (84887be)",
                "Name sidebar sessions by their task so same-project rows can be told apart (0753795)",
                "Name rows under Agents and Waiting by task and explain an empty list (93b63ea)",
                "Make the sidebar the only session list so sessions are not listed twice (4e4bb09)",
                "Open files and changes in a right side panel that can be pulled out or shown full size (e489fbf)",
                "List what agy wrote for the user next to Claude's artifacts (2596b90)",
                "Open the browser in the side panel, with pull out to a pane and full size (171e31d)",
                "Keep split, browser and need-you in fixed places in the title bar (c2c5ce0)",
                "Keep one session's changes, checks, files and browser side by side in the right panel (306c4e0)",
                "Keep one side panel open across sessions and leave only sessions in the sidebar (4e64fc1)",
                "Find everything from one search window in the title bar (192c488)",
                "Keep search and refresh where they are always visible (ecde809)",
                "Close the search window with a button too (c6584a0)",
                "Rank sessions by what the user asked, so past work is in the top results (37c23e5)",
                "Fold repeated runs and shorten rows, so results fit on one screen (95fdbe2)",
                "Resize the page beside the browser tabs; drop Changes from the title bar menu (873abf3)",
                "Show a page as mobile, tablet or desktop, since the panel is too narrow for desktop layouts (dd6cc3e)",
                "Landscape phone and tablet sizes, so sideways layouts can be checked (62b8150)",
                "Past sessions move into the search window, so there is one place to look (3efb6ba)",
                "Show pages on real devices, so sizes match what people hold (f3ca806)",
                "Tell files with the same name apart and offer other open projects (23f8c60)",
                "Put the browser tabs above the page at full size (e161c32)",
                "Show wait reason label and Changes button (607d925)",
                "Polish search session rows and single-tab browser layout (15f8cb1)",
                "Search text inside files from the tree's field (8d567a1)",
                "Mark only sessions that need the user (6fd9ad7)",
                "Make the session-first layout the default (a869665)",
            ]),
            Section(title: "Changed", items: [
                "Hide the side panel from one place and put Checks after Changes (406f427)",
                "Open search in the middle of the window from one button (6b3f718)",
                "Stop rereading unchanged sessions and doing work nobody sees (7be0de1)",
            ]),
            Section(title: "Documentation", items: [
                "Agree on naming sessions by task before building it (5e67fe2)",
                "Settle how sidebar rows and the need-you panel behave (fd7f937)",
                "Split at full size in one press, and keep new sessions clear of a full-size section (f253e65)",
                "Describe the session-first layout (6af029d)",
            ]),
            Section(title: "Fixed", items: [
                "Name command sessions by their arguments and ignore exited panes (f315a78)",
                "Make the Agents and Waiting row tests build, and settle how splitting leaves full size (415e30d)",
                "Show the file tree when files are restored at launch (6566baf)",
                "Keep the side panel open when a project without a session is chosen (85d2fd8)",
                "Make the prompt of the search window readable (e34d4f6)",
                "Hold a still of the page while its size changes, so switching does not flicker (a4a1c95)",
                "Make the selected row plain to see while moving with the arrows (4527f3e)",
                "Lay device pages out in proportion and fill the panel (91c1928)",
                "Keep comments, new sessions and browser sizes right while moving around (785d3b5)",
                "Reopen a closed tab as its own session (02ef273)",
                "Keep the title row level with the sidebar's buttons (a3eb0e7)",
                "Say why a search shows nothing (1f070e9)",
                "Centre the title row beside the sidebar's buttons (afc009b)",
                "Search text in the hidden files the tree shows (3daa37b)",
            ]),
        ]
    )
}
