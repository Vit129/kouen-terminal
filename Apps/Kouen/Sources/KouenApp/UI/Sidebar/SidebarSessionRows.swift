import AppKit
import KouenCore

// MARK: - Session rows

@MainActor
final class SidebarTitlebarHeaderView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseUp(with event: NSEvent) {
        if zoomWindowIfDoubleClick(event) { return }
        super.mouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let right = SessionCoordinator.shared.settings.sidebarOnRight
        let item = NSMenuItem(
            title: right ? "Move Sidebar to Left" : "Move Sidebar to Right",
            action: #selector(toggleSidebarPositionFromMenu),
            keyEquivalent: ""
        )
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc private func toggleSidebarPositionFromMenu() {
        let split = window?.contentViewController as? MainSplitViewController
        split?.toggleSidebarPosition()
    }
}
