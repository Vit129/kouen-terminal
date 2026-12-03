import AppKit
import KouenIPC

@MainActor
enum SidebarPRFeedbackPresenter {
    static func send(
        for card: SidebarSessionCardItem,
        in directory: String,
        sessions: [SessionGroup]
    ) async {
        let settingsPath = SessionCoordinator.shared.settings.agentBridgePath
        let decision = await SidebarPRFeedbackRouter.fetchAndEvaluate(
            worktreePath: directory,
            sessionID: card.sessionID,
            sessions: sessions,
            settingsPath: settingsPath
        )

        switch decision {
        case let .nothingToFix(prNumber):
            showNotice("PR #\(prNumber): no failing checks or unresolved comments")
        case let .error(message):
            showError(message)
        case let .confirmStale(prompt, targetSurfaceID, prNumber, headSha, localHead):
            guard confirmStaleSend(prNumber: prNumber, headSha: headSha, localHead: localHead) else { return }
            await deliver(prompt: prompt, to: targetSurfaceID, prNumber: prNumber)
        case let .send(prompt, targetSurfaceID, prNumber):
            await deliver(prompt: prompt, to: targetSurfaceID, prNumber: prNumber)
        }
    }

    private static func deliver(prompt: String, to surfaceID: UUID, prNumber: Int) async {
        let sent = await ReviewAgentDelivery.send(prompt, to: surfaceID)
        if sent {
            showNotice("✓ Sent PR #\(prNumber) feedback to agent")
        } else {
            showError("Could not send PR feedback to the agent pane. Check that the pane is ready and retry.")
        }
    }

    private static func confirmStaleSend(prNumber: Int, headSha: String, localHead: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "PR head differs from local HEAD, send anyway?"
        alert.informativeText = "PR #\(prNumber) head is \(headSha.prefix(8)), while local HEAD is \(localHead.prefix(8))."
        alert.addButton(withTitle: "Send Anyway")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func showNotice(_ message: String) {
        if let host = (NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.contentView != nil }))?.contentView {
            Toast.show(message, in: host, hold: 2.5)
        } else {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = message
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    private static func showError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could not send PR feedback"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
