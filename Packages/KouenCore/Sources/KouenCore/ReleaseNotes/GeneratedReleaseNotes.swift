// Generated from the CHANGELOG.md [4.32.0] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.32.0",
        changelogDigest: "7d3a2745bd72fd00",
        sections: [
            Section(title: "Added", items: [
                "Bring a closed tab back with Cmd+Shift+T, the Session menu or Cmd+P (7800c24)",
                "Read the jobs a claude rc pane runs for the phone (563d237)",
                "Read agy's phone jobs and the conversation of any phone job (be09a34)",
                "List work sent from the phone in the sidebar, to read and continue it (43ce593)",
                "Show phone jobs in the project they work in (81b0c5c)",
                "Let the continued session take the place of a phone job's row (8b81051)",
                "Keep a continued agy job out of the sidebar after its session closes (84984b8)",
            ]),
            Section(title: "Changed", items: [
                "Make the session-first layout the only layout (a5cddc1)",
                "Watch agy store with FSEvents so phone jobs appear quickly (2d66d52)",
            ]),
            Section(title: "Documentation", items: [
                "Describe the one window layout (bc9a3d8)",
                "Describe phone jobs and sessions outside every project (fbd2a75)",
                "Cover phone jobs everywhere and drop names that left the code (64b8438)",
                "Describe the whole session-first window in one place per document (d2da13e)",
            ]),
            Section(title: "Fixed", items: [
                "Give a session outside every project a row in the sidebar (7ac0867)",
                "Stop reading the whole home folder for code completion (be2213e)",
                "Keep an agy phone job listed on a day with many terminal conversations (9592e73)",
                "Match UTC +00:00 suffix in agy phone job cutoff query (68d1777)",
                "Stop reads of agy's store from causing the next read (3df08ed)",
            ]),
        ]
    )
}
