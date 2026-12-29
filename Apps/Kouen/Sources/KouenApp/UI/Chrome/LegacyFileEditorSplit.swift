import AppKit
import KouenCore

/// Legacy left-hand split panel used when `KouenSettings.sessionFirstLayout` is off.
/// Keeping it isolated preserves the exact pre-side-panel view tree and constraints.
@MainActor
final class LegacyFileEditorSplit {
    private unowned let containerView: NSView
    private unowned let terminalHost: NSView
    private unowned let tabBarDivider: NSView

    private(set) var panel: NSView?
    private var editorWidthConstraint: NSLayoutConstraint?
    private var editorDivider: EditorDividerView?
    var terminalHostLeading: NSLayoutConstraint?

    var isVisible: Bool { panel != nil }

    init(containerView: NSView, terminalHost: NSView, tabBarDivider: NSView) {
        self.containerView = containerView
        self.terminalHost = terminalHost
        self.tabBarDivider = tabBarDivider
    }

    func setupInitialLeadingConstraint() {
        let leading = terminalHost.leadingAnchor.constraint(equalTo: containerView.leadingAnchor)
        leading.isActive = true
        terminalHostLeading = leading
    }

    func show(populate: (NSView) -> Void) {
        guard panel == nil else { return }
        let newPanel = NSView()
        newPanel.wantsLayer = true
        newPanel.layer?.borderColor = KouenDesign.chrome.border.cgColor
        newPanel.layer?.borderWidth = 1
        newPanel.translatesAutoresizingMaskIntoConstraints = false
        populate(newPanel)

        containerView.addSubview(newPanel)
        let initialWidth = containerView.bounds.width > 0 ? containerView.bounds.width * 0.4 : 400
        let widthC = newPanel.widthAnchor.constraint(equalToConstant: initialWidth)
        widthC.priority = .defaultHigh
        NSLayoutConstraint.activate([
            newPanel.topAnchor.constraint(equalTo: tabBarDivider.bottomAnchor, constant: 2),
            newPanel.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
            newPanel.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            widthC,
            newPanel.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
        ])
        editorWidthConstraint = widthC

        let divider = EditorDividerView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthConstraint = widthC
        divider.containerView = containerView
        containerView.addSubview(divider)
        NSLayoutConstraint.activate([
            divider.topAnchor.constraint(equalTo: newPanel.topAnchor),
            divider.bottomAnchor.constraint(equalTo: newPanel.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: newPanel.trailingAnchor, constant: -2),
            divider.widthAnchor.constraint(equalToConstant: 5),
        ])
        editorDivider = divider

        terminalHostLeading?.isActive = false
        let leading = terminalHost.leadingAnchor.constraint(equalTo: newPanel.trailingAnchor)
        leading.isActive = true
        terminalHostLeading = leading

        panel = newPanel
        refreshFill()
        layoutSynchronously()
    }

    func hide() {
        guard let panel else { return }
        panel.removeFromSuperview()
        editorDivider?.removeFromSuperview()
        self.panel = nil
        editorWidthConstraint = nil
        editorDivider = nil
        terminalHostLeading?.isActive = false
        let restored = terminalHost.leadingAnchor.constraint(equalTo: containerView.leadingAnchor)
        restored.isActive = true
        terminalHostLeading = restored
        layoutSynchronously()
    }

    func refreshFill() {
        guard let panel else { return }
        let opacity = CGFloat(KouenSettings.clampedOpacity(SessionCoordinator.shared.settings.backgroundOpacity))
        panel.layer?.backgroundColor = KouenChrome.current.terminalBackground
            .withAlphaComponent(opacity).cgColor
    }

    func layoutSynchronously() {
        let hosts = SessionCoordinator.shared.terminalHosts.allHosts()
        hosts.forEach { $0.setPresentsWithTransaction(true) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerView.layout()
        CATransaction.commit()
        hosts.forEach { $0.setPresentsWithTransaction(false) }
    }
}
