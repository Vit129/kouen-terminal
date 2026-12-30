// Generated from the CHANGELOG.md [4.32.0] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.32.0",
        changelogDigest: "9ff71fffa99a7dec",
        sections: [
            Section(title: "Added", items: [
                "Bring a closed tab back with Cmd+Shift+T, the Session menu or Cmd+P (7800c24)",
                "Read the jobs a claude rc pane runs for the phone (563d237)",
                "Read agy's phone jobs and the conversation of any phone job (462dac9)",
                "List work sent from the phone in the sidebar, to read and continue it (b7083b9)",
                "Show phone jobs in the project they work in (21e86ac)",
                "Let the continued session take the place of a phone job's row (0382035)",
                "Keep a continued agy job out of the sidebar after its session closes (170a73d)",
            ]),
            Section(title: "Changed", items: [
                "Make the session-first layout the only layout (8a08bd3)",
                "Watch agy store with FSEvents so phone jobs appear quickly (06322af)",
            ]),
            Section(title: "Documentation", items: [
                "Describe the one window layout (8f39ffa)",
                "Describe phone jobs and sessions outside every project (240c3a9)",
                "Cover phone jobs everywhere and drop names that left the code (5abe473)",
            ]),
            Section(title: "Fixed", items: [
                "Give a session outside every project a row in the sidebar (f85a809)",
                "Stop reading the whole home folder for code completion (0cfb55e)",
                "Keep an agy phone job listed on a day with many terminal conversations (ce59707)",
                "Match UTC +00:00 suffix in agy phone job cutoff query (af54a9c)",
                "Stop reads of agy's store from causing the next read (f3cfbbb)",
            ]),
        ]
    )
}
