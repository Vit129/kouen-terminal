// Generated from the CHANGELOG.md [4.30.4] block by Scripts/generate-release-notes.swift.
// DO NOT EDIT BY HAND — regenerate in release prep after updating CHANGELOG.md:
//   swift Scripts/generate-release-notes.swift
// Drift guards: ReleaseNotesGuardTests (version + changelog digest), package-app.sh.

extension ReleaseNotes {
    public static let current = ReleaseNotes(
        version: "4.30.4",
        changelogDigest: "c6ae9c79986c39c1",
        sections: [
            Section(title: "Fixed", items: [
                "Quote shell/JS inputs, gate runScript on project trust; build-release installer order rule",
            ]),
            Section(title: "Documentation", items: [
                "Adopt 4-doc model with PROJECT_STRUCTURE.md and retire CONTEXT.md (#241) (2e31751)",
                "Merge installer script fixes before installing from Kouen (#242) (d170969)",
            ]),
            Section(title: "Fixed", items: [
                "Quote shell/JS inputs and gate runScript on project trust (#243) (bd8a559)",
            ]),
        ]
    )
}
