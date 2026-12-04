import AppKit
import KouenCore
import KouenIPC
import KouenTerminalKit

/// Compact bar on a terminal pane whose agent recovery is `.expired`, `.retryable` or `.unresolved`.
/// Removed when the state clears or the user clicks Dismiss.
@MainActor
final class AgentRecoveryBar: NSView {
    private weak var host: TerminalHostView?
    private let surfaceID: SurfaceID
    private var shownState: AgentRecoveryState?

    static func isActionable(_ state: AgentRecoveryState) -> Bool {
        state == .expired || state == .retryable || state == .unresolved
    }

    /// Reconcile the bar on `host` with the latest recovery info (nil/non-actionable removes it).
    static func sync(on host: TerminalHostView, recovery: PaneRecoveryInfo?) {
        let existing = host.subviews.first(where: { $0 is AgentRecoveryBar }) as? AgentRecoveryBar
        guard let recovery, isActionable(recovery.state) else {
            existing?.removeFromSuperview()
            return
        }
        if let existing, existing.shownState == recovery.state { return }
        existing?.removeFromSuperview()
        let bar = AgentRecoveryBar(host: host, recovery: recovery)
        bar.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            bar.topAnchor.constraint(equalTo: host.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    private init(host: TerminalHostView, recovery: PaneRecoveryInfo) {
        self.host = host
        self.surfaceID = host.surfaceID
        self.shownState = recovery.state
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        build(recovery)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func build(_ r: PaneRecoveryInfo) {
        let agent = String(describing: r.agentKind).capitalized
        let sid = r.agentSessionID.map { String($0.prefix(8)) + "…" }
        let text: String
        var buttons: [NSButton] = []
        switch r.state {
        case .expired:
            text = "Previous \(agent) session\(sid.map { " (\($0))" } ?? "") expired or was removed."
            buttons = [btn("Start Fresh \(agent)", #selector(startFresh), true), btn("Dismiss", #selector(dismiss), false)]
        case .retryable:
            text = "\(agent) session\(sid.map { " (\($0))" } ?? "") did not resume automatically."
            buttons = [btn("Retry Resume", #selector(retry), true), btn("Start Fresh", #selector(startFresh), false),
                       btn("Dismiss", #selector(dismiss), false)]
        default:
            text = "\(agent) was running before restart (no session ID captured)."
            buttons = [btn("Start Fresh \(agent)", #selector(startFresh), true), btn("Dismiss", #selector(dismiss), false)]
        }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11.5)
        label.textColor = NSColor.white.withAlphaComponent(0.8)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = r.failureReason
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [label, NSView()] + buttons)
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    private func btn(_ title: String, _ action: Selector, _ accent: Bool) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = .systemFont(ofSize: 11, weight: .medium)
        b.contentTintColor = accent ? NSColor.systemOrange : NSColor.white.withAlphaComponent(0.55)
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }

    private func send(_ request: IPCRequest) {
        let id = surfaceID.uuidString
        removeFromSuperview()
        _ = id
        Task { @MainActor in
            await SessionCoordinator.shared.requestDaemon(request)
            await SessionCoordinator.shared.syncFromDaemon()
        }
    }

    @objc private func startFresh() { send(.startFreshSurfaceRecovery(surfaceID: surfaceID.uuidString)) }
    @objc private func retry() { send(.retrySurfaceRecovery(surfaceID: surfaceID.uuidString)) }
    @objc private func dismiss() { send(.dismissSurfaceRecovery(surfaceID: surfaceID.uuidString)) }
}
