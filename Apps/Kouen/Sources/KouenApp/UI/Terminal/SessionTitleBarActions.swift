import AppKit
import KouenCore
import KouenIPC
import SwiftUI

/// Split, browser and side panel buttons of the title bar. They act on the active pane and never move or hide.
@MainActor
struct SessionTitleBarActions: View {
    /// Changes when the current session changes state, which is when its agent may have made something new.
    let tabID: TabID?
    let status: TabStatus?

    @State private var paneID: PaneID?
    @State private var artifactCount = 0
    @State private var anchor = MenuAnchor()

    var body: some View {
        HStack(spacing: KouenDesign.Spacing.xs) {
            Group {
                button("rectangle.righthalf.inset.filled", "Split Right (⌘D)", id: "btn_splitRight_titleBar") {
                    SessionCoordinator.shared.splitActivePane(direction: .horizontal)
                }
                button("rectangle.bottomhalf.inset.filled", "Split Down (⌘⇧D)", id: "btn_splitDown_titleBar") {
                    SessionCoordinator.shared.splitActivePane(direction: .vertical)
                }
                button("safari", browserHelp, id: "btn_browserMenu_titleBar") {
                    Task { await showBrowserMenu() }
                }
                .background(MenuAnchorView(anchor: anchor))
                // Drawn over the icon, so a new count does not push the other buttons.
                .overlay(alignment: .topTrailing) {
                    if artifactCount > 0 {
                        Text("\(min(artifactCount, 99))")
                            .font(KouenDesign.Typography.SUI.caption2)
                            .monospacedDigit()
                            .foregroundStyle(Color(KouenDesign.chrome.accent))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            .disabled(tabID == nil)
            // History and Automations also open without a session, so this one always works.
            button("sidebar.right", "Show or Hide Side Panel (⌘⇧\\)", id: "btn_sidePanel_titleBar") {
                (anchor.view?.window?.contentViewController as? MainSplitViewController)?.contentVC.toggleSidePanel()
            }
        }
        .onAppear { paneID = SessionPanelMenu.activePaneID }
        .onReceive(NotificationCenter.default.publisher(for: NotificationBus.shared.snapshotChanged)) { _ in
            let active = SessionPanelMenu.activePaneID
            if paneID != active { paneID = active }
        }
        .task(id: CountKey(paneID: paneID, status: status)) {
            guard let paneID else {
                artifactCount = 0
                return
            }
            let made = await SessionPanelMenu.made(paneID: paneID)
            guard !Task.isCancelled else { return }
            artifactCount = made.artifacts.count + made.documents.count
        }
    }

    private struct CountKey: Equatable {
        let paneID: PaneID?
        let status: TabStatus?
    }

    private var browserHelp: String {
        artifactCount > 0 ? "Browser, Artifacts (\(artifactCount)) and Changes" : "Browser, Artifacts and Changes"
    }

    private func button(_ symbol: String, _ help: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(KouenDesign.Typography.SUI.bodyStrong)
                .frame(width: KouenDesign.tabPillHeight, height: KouenDesign.tabPillHeight)
        }
        .buttonStyle(TabBarIconButtonStyle())
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier(id)
    }

    private func showBrowserMenu() async {
        var made: (artifacts: [ClaudeArtifact], documents: [AntigravityArtifact]) = ([], [])
        if let paneID = SessionPanelMenu.activePaneID {
            made = await SessionPanelMenu.made(paneID: paneID)
        }
        artifactCount = made.artifacts.count + made.documents.count
        guard let view = anchor.view, view.window != nil else { return }
        SessionPanelMenu.shared.makeMenu(artifacts: made.artifacts, documents: made.documents, includesBrowser: true)
            .popUp(positioning: nil, at: NSPoint(x: 0, y: -KouenDesign.Spacing.xs), in: view)
    }
}

@MainActor
private final class MenuAnchor {
    weak var view: NSView?
}

private struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}
