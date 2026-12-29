import AppKit
import KouenCore

/// Manages browser pane creation, collection, and detachment within a PaneContainerView.
/// Owned by PaneContainerView; extracted from the build/collect/detach cluster there.
@MainActor
final class BrowserIntegrationController {
    private var panes: [PaneID: BrowserPaneView]

    init(existingPanes: [PaneID: BrowserPaneView] = [:]) {
        self.panes = existingPanes
    }

    // MARK: - Build

    func buildNode(_ leaf: BrowserLeaf, into parent: NSView) {
        let bv: BrowserPaneView
        if let existing = panes.removeValue(forKey: leaf.id) {
            bv = existing
        } else if let pending = SessionCoordinator.shared.splitPaneCoordinator.takeBackgroundBrowserPane(for: leaf.id) {
            bv = pending
        } else {
            let allowLocalFile = SessionCoordinator.shared.splitPaneCoordinator.consumeTrustedLocalHTML(for: leaf.id, url: leaf.url)
            bv = BrowserPaneView(url: leaf.url, paneID: leaf.id, allowLocalFile: allowLocalFile)
        }
        let paneIDCopy = leaf.id
        Self.configureCallbacks(for: bv, paneID: paneIDCopy)
        bv.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(bv)
        NSLayoutConstraint.activate([
            bv.topAnchor.constraint(equalTo: parent.topAnchor),
            bv.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            bv.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            bv.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }

    static func configureCallbacks(
        for bv: BrowserPaneView,
        paneID: PaneID,
        showsMoveToSidePanel: Bool = false,
        onMoveToSidePanel: (() -> Void)? = nil
    ) {
        bv.onClosePaneRequested = {
            SessionCoordinator.shared.splitPaneCoordinator.closeBrowserPane(paneID: paneID)
        }
        bv.onViewSourceRequested = { url in
            // Dedicated notification, not "KouenOpenFilePreview" — that name's handler
            // redirects .html/.htm straight back into the browser pane (the normal
            // terminal-link-click behavior), which would just bounce View Source back
            // to where it started instead of ever reaching the file editor.
            NotificationCenter.default.post(name: Notification.Name("KouenOpenFilePreviewForceEdit"), object: nil, userInfo: ["path": url.path])
        }
        bv.showsMoveToSidePanelButton = showsMoveToSidePanel
        bv.onMoveToSidePanelRequested = onMoveToSidePanel
    }

    /// Dispose panes from the previous tree that were not claimed by a live browser leaf.
    /// Called after the complete tree has been built so panes reused in the new tree survive.
    func disposeUnclaimedPanes() {
        for pane in panes.values {
            pane.prepareForDisposal()
        }
        panes.removeAll()
    }

    // MARK: - Collect

    func collectBrowserPanes(in view: NSView) -> [PaneID: BrowserPaneView] {
        var result: [PaneID: BrowserPaneView] = [:]
        collect(in: view, into: &result)
        return result
    }

    // MARK: - Detach

    func detachBrowsers(in view: NSView) {
        for sub in view.subviews {
            if sub is BrowserPaneView {
                sub.removeFromSuperview()
            } else {
                detachBrowsers(in: sub)
            }
        }
    }

    // MARK: - Private

    private func collect(in view: NSView, into result: inout [PaneID: BrowserPaneView]) {
        for sub in view.subviews {
            if let browser = sub as? BrowserPaneView {
                result[browser.paneID] = browser
            } else {
                collect(in: sub, into: &result)
            }
        }
    }
}
