import AppKit
import KouenCore
import KouenIPC
import SwiftUI

/// The session menu and row dragging of the session-first layout, where the sidebar replaces
/// what the tab strip offered.
@MainActor
enum SidebarSessionRowMenu {
    /// Read once, so switching the setting never leaves half of each layout on screen.
    static let sessionFirstAtLaunch = SessionCoordinator.shared.settings.sessionFirstLayout

    enum Command: Equatable {
        case rename, togglePin, splitRight, splitDown, copyDirectory, close, closeOthers
    }

    struct Item: Equatable {
        let command: Command
        let title: String
        var isChecked = false
        var startsGroup = false
    }

    /// Empty for a row with no session (idle checkout, discovered worktree).
    static func items(for sessionID: SessionID?, in sessions: [SessionGroup]) -> [Item] {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return [] }
        var items = [
            Item(command: .rename, title: "Rename…"),
            Item(command: .togglePin, title: "Pin — Keep Running After Quit", isChecked: isPinned(session)),
            Item(command: .splitRight, title: "Split Right", startsGroup: true),
            Item(command: .splitDown, title: "Split Down"),
            Item(command: .copyDirectory, title: "Copy Working Directory", startsGroup: true),
            Item(command: .close, title: "Close Session", startsGroup: true),
        ]
        if sessions.count > 1 {
            items.append(Item(command: .closeOthers, title: "Close Other Sessions"))
        }
        return items
    }

    /// A tab pinned from the old tab strip keeps its session running too.
    static func isPinned(_ session: SessionGroup) -> Bool {
        session.persistent || session.tabs.contains(where: \.persistent)
    }

    static func perform(
        _ command: Command,
        on sessionID: SessionID,
        confirm: @MainActor (_ title: String, _ message: String, _ button: String) -> Bool = askToClose,
        pasteboard: NSPasteboard = .general,
        renamePrompt: ((String) -> String?)? = nil
    ) {
        let coordinator = SessionCoordinator.shared
        guard let workspace = coordinator.snapshot.workspaces.first(where: { $0.sessions.contains { $0.id == sessionID } }),
              let session = workspace.sessions.first(where: { $0.id == sessionID }),
              let tab = session.activeTab ?? session.tabs.first
        else { return }

        switch command {
        case .rename:
            coordinator.beginRenameTab(tabID: tab.id, prompt: renamePrompt)
        case .togglePin:
            if isPinned(session) {
                if session.persistent {
                    coordinator.requestDaemon(.setSessionPersistent(sessionID: sessionID, persistent: false))
                }
                for pinned in session.tabs where pinned.persistent {
                    coordinator.requestDaemon(.setTabPersistent(tabID: pinned.id, persistent: false))
                }
            } else {
                coordinator.requestDaemon(.setSessionPersistent(sessionID: sessionID, persistent: true))
            }
            coordinator.syncFromDaemon()
        case .splitRight, .splitDown:
            let action: TabMenuSplitAction = command == .splitRight ? .right : .down
            coordinator.splitSession(workspaceID: workspace.id, sessionID: sessionID, direction: action.direction)
        case .copyDirectory:
            pasteboard.clearContents()
            pasteboard.setString(tab.cwd, forType: .string)
        case .close:
            let message = session.tabs.count > 1
                ? "This will close \(session.tabs.count) tabs and their running shells."
                : "This will close the session and its running shell."
            let name = tabDisplayTitle(tab)
            guard confirm("Close session \"\(name)\"?", message, "Close Session") else { return }
            coordinator.closeSession(session)
        case .closeOthers:
            let others = workspace.sessions.filter { $0.id != sessionID }
            guard !others.isEmpty,
                  confirm("Close \(others.count) other session\(others.count == 1 ? "" : "s")?",
                          "Their tabs and running shells will be closed, pinned ones too. This can't be undone.",
                          "Close Others")
            else { return }
            others.forEach(coordinator.closeSession)
            coordinator.selectSession(workspaceID: workspace.id, sessionID: sessionID)
        }
    }

    /// Neither button takes Return, so a stray keystroke cannot close running shells.
    static func askToClose(title: String, message: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = ""
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Reorder

    /// The index in the whole workspace order that puts `dragged` where `target` is on screen,
    /// or nil when the drop must do nothing. `cards` are in sidebar order.
    static func reorderIndex(
        dragging dragged: SessionID,
        onto target: SessionID,
        cards: [SidebarSessionCardItem],
        workspaceOrder: [SessionID]
    ) -> Int? {
        guard dragged != target,
              let from = cards.first(where: { $0.sessionID == dragged }),
              let to = cards.first(where: { $0.sessionID == target }),
              from.projectPath == to.projectPath,
              !from.isPrimaryCheckout
        else { return nil }
        var anchor = target
        // The primary checkout always shows first, so dropping on it means "right below it".
        if to.isPrimaryCheckout {
            let first = cards.first { $0.projectPath == to.projectPath && $0.sessionID != nil && !$0.isPrimaryCheckout }
            guard let firstID = first?.sessionID, firstID != dragged else { return nil }
            anchor = firstID
        }
        // Removing `dragged` then inserting at the anchor's old index lands it after the anchor
        // when moving down and before it when moving up, as the tab strip did.
        return workspaceOrder.firstIndex(of: anchor)
    }

    static func drop(_ dragged: SessionID, onto target: SessionID, model: SidebarListModel) -> Bool {
        let cards = model.rows.compactMap { row -> SidebarSessionCardItem? in
            if case let .sessionItem(card) = row { card } else { nil }
        }
        guard let workspaceID = model.activeWorkspaceID,
              let index = reorderIndex(dragging: dragged, onto: target, cards: cards,
                                       workspaceOrder: model.sessions.map(\.id))
        else { return false }
        SessionCoordinator.shared.reorderSession(workspaceID: workspaceID, sessionID: dragged, toIndex: index)
        return true
    }
}

struct SidebarSessionMenuItems: View {
    let sessionID: SessionID?
    let sessions: [SessionGroup]

    var body: some View {
        ForEach(SidebarSessionRowMenu.items(for: sessionID, in: sessions), id: \.title) { item in
            if item.startsGroup { Divider() }
            Button {
                if let sessionID { SidebarSessionRowMenu.perform(item.command, on: sessionID) }
            } label: {
                if item.isChecked {
                    Label(item.title, systemImage: "checkmark")
                } else {
                    Text(item.title)
                }
            }
        }
    }
}

/// Lets a session row be dragged onto another row of its project.
struct SidebarSessionRowDrag: ViewModifier {
    let sessionID: SessionID?
    let model: SidebarListModel

    func body(content: Content) -> some View {
        if SidebarSessionRowMenu.sessionFirstAtLaunch, let sessionID {
            content
                .draggable(sessionID.uuidString)
                .dropDestination(for: String.self) { items, _ in
                    guard let dragged = items.first.flatMap(UUID.init(uuidString:)) else { return false }
                    return SidebarSessionRowMenu.drop(dragged, onto: sessionID, model: model)
                }
        } else {
            content
        }
    }
}
