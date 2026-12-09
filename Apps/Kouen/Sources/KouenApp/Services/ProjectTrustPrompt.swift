import AppKit
import Foundation
import KouenCore
import KouenSettings

/// Prompts the user to approve untrusted `kouen.json` scripts (`setupScript` / `archiveScript`)
/// before running them in the GUI app, recording the `(canonicalRepoPath, sha256)` pair on approval.
@MainActor
enum ProjectTrustPrompt {
    /// Returns `true` if `repoPath`'s `kouen.json` is already trusted (or has no repo scripts
    /// requiring approval), or if the user explicitly approves it in the confirmation dialog.
    static func ensureTrustedIfNeeded(
        repoPath: String,
        config: ProjectConfig? = nil,
        store: ProjectTrustStore = .shared,
        confirm: ((_ canonicalRepoPath: String, _ setupScript: String?, _ archiveScript: String?) -> Bool)? = nil
    ) -> Bool {
        guard store.needsApproval(repoPath: repoPath) else { return true }
        let resolved = config ?? ProjectConfig.load(from: repoPath)
        let setup = resolved?.setupScript?.isEmpty == false ? resolved?.setupScript : nil
        let archive = resolved?.archiveScript?.isEmpty == false ? resolved?.archiveScript : nil
        let canonical = ProjectTrustStore.canonicalRepoPath(repoPath)

        let approved: Bool
        if let confirm {
            approved = confirm(canonical, setup, archive)
        } else {
            approved = presentAlert(canonicalRepoPath: canonical, setupScript: setup, archiveScript: archive)
        }
        if approved {
            _ = try? store.trust(repoPath: canonical)
        }
        return approved
    }

    private static func presentAlert(
        canonicalRepoPath: String,
        setupScript: String?,
        archiveScript: String?
    ) -> Bool {
        if NSClassFromString("XCTest") != nil {
            return false
        }
        var lines: [String] = [
            "Repository: \(canonicalRepoPath)",
            "This repository's kouen.json defines scripts that have not been approved yet:",
        ]
        if let setupScript {
            lines.append("• setupScript: \(setupScript)")
        }
        if let archiveScript {
            lines.append("• archiveScript: \(archiveScript)")
        }
        lines.append("Approval is tied to this kouen.json hash and will be requested again if the file changes.")

        let alert = NSAlert()
        alert.messageText = "Trust Repository Scripts?"
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Trust & Run")
        alert.addButton(withTitle: "Skip Scripts")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
