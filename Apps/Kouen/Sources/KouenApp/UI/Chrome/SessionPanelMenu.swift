import AppKit
import KouenCore
import KouenIPC

/// The menu for what a pane's agent made: the artifacts Claude published or the documents agy
/// wrote, the gallery, and its changes. Everything here opens with a click, without asking the
/// agent. The title bar's button also stands for the browser, so there the menu starts with it.
@MainActor
final class SessionPanelMenu: NSObject {
    static let shared = SessionPanelMenu()
    /// Lists every artifact of the account and offers new ones (docs, slides, design, …).
    static let galleryURL = URL(string: "https://claude.ai/code/artifacts")!
    private static let maxListed = 15

    /// The pid of the Claude process in `paneID`. A split tab only trusts the per-pane entry:
    /// `tab.agent` may belong to the other pane.
    nonisolated static func claudePID(paneID: PaneID, in tab: Tab) -> Int32? {
        let leaves = tab.rootPane.allLeaves()
        guard let leaf = leaves.first(where: { $0.id == paneID }) else { return nil }
        let surfaceID = leaf.activeSurfaceID ?? leaf.surfaceID
        if let agent = tab.paneAgents?[surfaceID.uuidString] {
            return agent.kind == .claudeCode ? agent.pid : nil
        }
        guard leaves.count == 1, leaf.surfaceIDs.count == 1, let agent = tab.agent, agent.kind == .claudeCode else { return nil }
        return agent.pid
    }

    /// The agy session running in `paneID`. A record outlives its agent, so agy must be live there.
    nonisolated static func antigravitySessionID(paneID: PaneID, in tab: Tab) -> String? {
        let leaves = tab.rootPane.allLeaves()
        guard let leaf = leaves.first(where: { $0.id == paneID }) else { return nil }
        let surfaceID = leaf.activeSurfaceID ?? leaf.surfaceID
        let isOnlySurface = leaves.count == 1 && leaf.surfaceIDs.count == 1
        guard let live = tab.paneAgents?[surfaceID.uuidString] ?? (isOnlySurface ? tab.agent : nil),
              live.kind == .antigravity else { return nil }
        return tab.rootPane.allSurfaceRecoveries()
            .first { $0.surfaceID == surfaceID && $0.recovery.agentKind == .antigravity }?.recovery.agentSessionID
    }

    /// The pane that split acts on: the active terminal, or the last one when a browser is active.
    static var activePaneID: PaneID? {
        let coordinator = SessionCoordinator.shared
        guard let tab = coordinator.snapshot.activeWorkspace?.activeTab else { return nil }
        return coordinator.activeSurfaceID.flatMap { coordinator.paneID(for: $0, in: tab.rootPane) }
            ?? tab.rootPane.allLeaves().last?.id
    }

    static func made(paneID: PaneID) async -> (artifacts: [ClaudeArtifact], documents: [AntigravityArtifact]) {
        (await artifacts(paneID: paneID), await documents(paneID: paneID))
    }

    static func documents(paneID: PaneID) async -> [AntigravityArtifact] {
        guard let tab = SessionCoordinator.shared.snapshot.activeWorkspace?.activeTab,
              let sessionID = antigravitySessionID(paneID: paneID, in: tab) else { return [] }
        return await Task.detached(priority: .userInitiated) {
            AntigravityArtifactIndex.artifacts(sessionID: sessionID)
        }.value
    }

    static func artifacts(paneID: PaneID) async -> [ClaudeArtifact] {
        guard let tab = SessionCoordinator.shared.snapshot.activeWorkspace?.activeTab,
              let pid = claudePID(paneID: paneID, in: tab) else { return [] }
        return await Task.detached(priority: .userInitiated) {
            guard let transcript = ClaudeSessionLocator.transcriptURL(pid: pid) else { return [] }
            return await ClaudeArtifactIndex.shared.artifacts(inTranscript: transcript)
        }.value
    }

    func makeMenu(artifacts: [ClaudeArtifact], documents: [AntigravityArtifact] = [], includesBrowser: Bool = false) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if includesBrowser {
            add("Browser", "safari", #selector(MenuTarget.openBrowserPane), binding: BannerShortcutRegistry.browserPane, to: menu)
            menu.addItem(.separator())
        }
        if !artifacts.isEmpty {
            menu.addItem(.sectionHeader(title: "Artifacts in this session (\(artifacts.count))"))
        }
        for artifact in artifacts.prefix(Self.maxListed) {
            let item = add("\(artifact.title.prefix(60))", "doc.richtext", #selector(openArtifact), target: self, to: menu)
            item.representedObject = artifact.url
            item.toolTip = artifact.title
        }
        if !documents.isEmpty {
            menu.addItem(.sectionHeader(title: "Written by agy in this session (\(documents.count))"))
        }
        for document in documents.prefix(Self.maxListed) {
            let item = add("\(document.title.prefix(60))", document.isWebPage ? "globe" : "doc.text",
                           #selector(openDocument), target: self, to: menu)
            item.representedObject = document.url
            item.toolTip = document.summary ?? document.url.lastPathComponent
        }
        let gallery = add("All Artifacts…", "square.grid.2x2", #selector(openArtifact), target: self, to: menu)
        gallery.representedObject = Self.galleryURL

        // Next to the title bar's button the side panel already shows a Changes tab.
        if !includesBrowser {
            menu.addItem(.separator())
            add("Changes", "plus.forwardslash.minus", #selector(MenuTarget.toggleReviewChanges), binding: BannerShortcutRegistry.reviewChanges, to: menu)
        }
        return menu
    }

    @discardableResult
    private func add(_ title: String, _ symbol: String, _ action: Selector, target: AnyObject = MenuTarget.shared,
                     binding: Keybinding? = nil, to menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: binding?.keyChar ?? "")
        item.keyEquivalentModifierMask = binding?.modifiers.modifierFlags ?? []
        item.target = target
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        menu.addItem(item)
        return item
    }

    @objc private func openArtifact(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        Self.open(url)
    }

    /// Web pages open in the browser, Markdown in the file preview.
    @objc private func openDocument(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        if ["html", "htm"].contains(url.pathExtension.lowercased()) {
            Self.open(url)
        } else {
            NotificationCenter.default.post(name: Notification.Name("KouenOpenFilePreview"), object: nil, userInfo: ["path": url.path])
        }
    }

    /// Shows `url` in this tab's browser pane, going back to its browser tab when it is already open.
    static func open(_ url: URL) {
        let coordinator = SessionCoordinator.shared
        if let tab = coordinator.snapshot.activeWorkspace?.activeTab,
           let paneID = DaemonSyncService.existingBrowserPaneID(inTab: tab),
           BrowserPaneRegistry.shared.get(paneID)?.selectTab(showing: url) == true {
            NotificationCenter.default.post(
                name: .kouenBrowserActivated,
                object: tab.id.uuidString,
                userInfo: ["userInitiated": true]
            )
            return
        }
        _ = coordinator.splitPaneCoordinator.openBrowserPane(url: url, direction: .horizontal)
    }
}
