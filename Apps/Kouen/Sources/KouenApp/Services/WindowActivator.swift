import AppKit

/// Brings the Kouen window forward. Called when the daemon pushes `.activateWindow` after
/// `kouen-cli workspace-open`, so the Mac window jumps to the session the CLI just opened.
@MainActor
enum WindowActivator {
    static func bringKouenToFront() {
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where window.canBecomeMain && !(window is NSPanel) {
            window.makeKeyAndOrderFront(nil)
            return
        }
    }
}
