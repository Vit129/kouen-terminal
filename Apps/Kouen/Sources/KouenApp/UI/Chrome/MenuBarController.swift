import AppKit
import KouenCore
import KouenIPC
import KouenSettings
import QuartzCore

/// macOS menu-bar status item: the Kouen mark, whose menu displays live Keep Awake /
/// Closed-Lid controls and active agent sessions. All session state comes from the
/// daemon-backed snapshot (`SessionCoordinator`) and awake state from `AwakeCoordinator`.
///
/// Owned by the `AppDelegate` for the app lifetime. The menu is rebuilt on each open
/// (`menuNeedsUpdate`) without blocking `@MainActor`.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    let statusItem: NSStatusItem
    private let visibilityProvider: () -> Bool
    private let awakeStatusProvider: () -> AwakeStatusSnapshot
    private let awakeSettingsProvider: () -> AwakeSettings
    private var statusDotLayer: CAShapeLayer?

    override convenience init() {
        self.init(visibilityProvider: { SessionCoordinator.shared.settings.showMenuBarIcon })
    }

    init(
        visibilityProvider: @escaping () -> Bool,
        awakeStatusProvider: @escaping () -> AwakeStatusSnapshot = { AwakeCoordinator.shared.status },
        awakeSettingsProvider: @escaping () -> AwakeSettings = { SessionCoordinator.shared.settings.awake }
    ) {
        self.visibilityProvider = visibilityProvider
        self.awakeStatusProvider = awakeStatusProvider
        self.awakeSettingsProvider = awakeSettingsProvider
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        if let button = statusItem.button {
            button.image = Self.markImage(pointSize: 17)
            button.imagePosition = .imageOnly
            button.toolTip = "Kouen — sessions & agents"
            button.setAccessibilityIdentifier("btn_statusItem_menuBar")
            button.wantsLayer = true
            let dot = CAShapeLayer()
            dot.frame = CGRect(x: 18, y: 12, width: 5, height: 5)
            dot.path = CGPath(ellipseIn: CGRect(origin: .zero, size: CGSize(width: 5, height: 5)), transform: nil)
            dot.isHidden = true
            button.layer?.addSublayer(dot)
            statusDotLayer = dot
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        statusItem.isVisible = visibilityProvider()
        updateStatusItemAppearance(awakeStatusProvider())
        NotificationCenter.default.addObserver(
            self, selector: #selector(settingsChanged(_:)),
            name: NotificationBus.shared.snapshotChanged, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(awakeStatusChanged(_:)),
            name: NotificationBus.shared.awakeStatusChanged, object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func settingsChanged(_ notification: Notification) {
        let visible = visibilityProvider()
        if statusItem.isVisible != visible { statusItem.isVisible = visible }
    }

    @objc private func awakeStatusChanged(_ notification: Notification) {
        updateStatusItemAppearance(awakeStatusProvider())
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        let coordinator = SessionCoordinator.shared
        // Pull the latest daemon truth so the menu is correct even if the app was idle.
        coordinator.syncFromDaemon(metadataOnly: true)
        rebuild(menu, snapshot: coordinator.snapshot)
        Task { @MainActor in
            await AwakeCoordinator.shared.refreshNow()
        }
    }

    func rebuildMenuForTesting(snapshot: SessionSnapshot = SessionSnapshot()) {
        guard let menu = statusItem.menu else { return }
        rebuild(menu, snapshot: snapshot)
    }

    private func rebuild(_ menu: NSMenu, snapshot: SessionSnapshot) {
        menu.removeAllItems()

        let awake = awakeStatusProvider()
        let awakeSettings = awakeSettingsProvider()
        updateStatusItemAppearance(awake)
        buildKeepAwakeSection(awake: awake, settings: awakeSettings, into: menu)

        addHeader("Sessions", to: menu)
        let rows = sessionRows(snapshot)
        if rows.isEmpty {
            let empty = NSMenuItem(title: "No sessions", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for row in rows { menu.addItem(sessionItem(row)) }
        }

        menu.addItem(.separator())
        let open = NSMenuItem(title: "Open Kouen", action: #selector(openKouen), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
    }

    // MARK: - Item builders

    private func addHeader(_ text: String, to menu: NSMenu) {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(string: text.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor.tertiaryLabelColor,
            .kern: 0.6,
        ])
        menu.addItem(item)
    }

    private func sessionItem(_ row: SessionRow) -> NSMenuItem {
        let workspace = row.workspace
        let session = row.session
        let item = NSMenuItem(title: session.name, action: #selector(activate(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = MenuRef(workspace.id, session.id)
        item.state = workspace.activeSessionID == session.id ? .on : .off

        let name = session.name.isEmpty ? sessionFolder(session) : session.name
        let title = NSMutableAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: row.agentKind != nil ? .medium : .regular),
            .foregroundColor: NSColor.labelColor,
        ])
        let detail = sessionDetail(session)
        if !detail.isEmpty {
            title.append(NSAttributedString(string: "   \(detail)", attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]))
        }
        item.attributedTitle = title

        if let kind = row.agentKind {
            let tint = NSColor.fromHex(SessionCoordinator.shared.settings.agentColorHex(for: kind)) ?? .secondaryLabelColor
            item.image = AgentIconRenderer.coloredOrMonogramImage(for: kind, size: 14, color: tint)
        }
        if let activity = row.activity, let badge = stateLabel(activity) {
            item.badge = NSMenuItemBadge(string: badge)
        }
        return item
    }

    // MARK: - Data

    private struct SessionRow {
        let workspace: Workspace
        let session: SessionGroup
        let agentKind: AgentKind?
        let activity: AgentActivity?
    }

    /// One row per session, carrying its highest-attention agent state (if any tab has a
    /// detected agent). Sorted so sessions needing input (awaiting/errored) sit on top.
    private func sessionRows(_ snapshot: SessionSnapshot) -> [SessionRow] {
        var rows: [SessionRow] = []
        for workspace in snapshot.workspaces {
            for session in workspace.sessions {
                var best: (AgentKind, AgentActivity)?
                for tab in session.tabs {
                    guard let kind = tab.effectiveAgentKind else { continue }
                    let activity = tab.agent?.activity ?? (tab.status == .waiting ? .awaiting : .idle)
                    if best == nil || rank(activity) > rank(best!.1) { best = (kind, activity) }
                }
                rows.append(SessionRow(workspace: workspace, session: session, agentKind: best?.0, activity: best?.1))
            }
        }
        return rows.sorted { rank($0.activity) > rank($1.activity) }
    }

    private func rank(_ activity: AgentActivity?) -> Int {
        switch activity {
        case .awaiting: return 3
        case .errored: return 2
        case .working: return 1
        case .idle: return 0
        case nil: return -1
        }
    }

    private func stateLabel(_ activity: AgentActivity) -> String? {
        switch activity {
        case .awaiting: return "Awaiting"
        case .errored: return "Error"
        case .working: return "Working"
        case .idle: return nil
        }
    }

    private func sessionFolder(_ session: SessionGroup) -> String {
        guard let tab = session.activeTab ?? session.tabs.first else { return "Session" }
        let name = KouenDesign.pathDisplayName(tab.cwd)
        return name.isEmpty ? "Session" : name
    }

    private func sessionDetail(_ session: SessionGroup) -> String {
        guard let tab = session.activeTab ?? session.tabs.first else { return "" }
        var parts: [String] = []
        if session.tabs.count > 1 { parts.append("\(session.tabs.count) tabs") }
        let folder = KouenDesign.shortenPath(tab.cwd)
        if !folder.isEmpty { parts.append(folder) }
        return parts.joined(separator: "  ·  ")
    }

    // MARK: - Actions

    /// `representedObject` payload: a workspace, optionally narrowed to one session.
    private final class MenuRef {
        let workspace: WorkspaceID
        let session: SessionID?
        init(_ workspace: WorkspaceID, _ session: SessionID? = nil) {
            self.workspace = workspace
            self.session = session
        }
    }

    @objc private func activate(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? MenuRef else { return }
        if let session = ref.session {
            SessionCoordinator.shared.selectSession(workspaceID: ref.workspace, sessionID: session)
        } else {
            SessionCoordinator.shared.selectWorkspace(ref.workspace)
        }
        bringToFront()
    }

    // MARK: - Keep Awake UI & Actions

    private func taggedItem(_ title: String, action: Selector?, id: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = action == nil ? nil : self
        item.identifier = NSUserInterfaceItemIdentifier(id)
        item.setAccessibilityIdentifier(id)
        return item
    }

    private func buildKeepAwakeSection(awake: AwakeStatusSnapshot, settings: AwakeSettings, into menu: NSMenu) {
        addHeader("Keep Awake", to: menu)

        let statusItemRow = taggedItem(Self.formatStatusLine(awake), action: nil, id: "lbl_awakeStatus_menuBar")
        statusItemRow.isEnabled = false
        menu.addItem(statusItemRow)

        if !awake.activeReasons.isEmpty {
            let reasonText = "Active: " + awake.activeReasons.joined(separator: ", ")
            let reasonRow = taggedItem(reasonText, action: nil, id: "lbl_awakeReasons_menuBar")
            reasonRow.isEnabled = false
            reasonRow.attributedTitle = NSAttributedString(string: reasonText, attributes: [
                .font: NSFont.systemFont(ofSize: KouenDesign.FontSize.chromeSmall),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
            menu.addItem(reasonRow)
        }

        if let warningText = Self.formatWarningLine(awake) {
            let warnRow = taggedItem(warningText, action: nil, id: "lbl_awakeWarning_menuBar")
            warnRow.isEnabled = false
            warnRow.attributedTitle = NSAttributedString(string: warningText, attributes: [
                .font: NSFont.systemFont(ofSize: KouenDesign.FontSize.chromeSmall, weight: .medium),
                .foregroundColor: awake.hasKernelDrift ? KouenChrome.current.danger : NSColor(KouenDesign.Colors.SUI.warning),
            ])
            menu.addItem(warnRow)
        }

        if awake.hasKernelDrift || (awake.kernelSleepDisabled == true && !awake.closedLidLeaseHeld) {
            let resetItem = taggedItem("Reset Stuck SleepDisabled", action: #selector(resetStuckSleepDisabled), id: "btn_resetSleepDisabled_menuBar")
            menu.addItem(resetItem)
        }

        let manualItem = taggedItem("Keep Mac Awake Now", action: #selector(toggleManualAwake), id: "chk_manualAwake_menuBar")
        manualItem.state = awake.manualMode == .off ? .off : .on
        menu.addItem(manualItem)

        let durationRoot = taggedItem("Keep Awake For…", action: nil, id: "mnu_awakeDuration_menuBar")
        let submenu = NSMenu()
        let durations: [(title: String, mode: ManualAwakeMode, id: String)] = [
            ("15 minutes", .forDuration(seconds: 900), "btn_awakeDuration15m_menuBar"),
            ("30 minutes", .forDuration(seconds: 1800), "btn_awakeDuration30m_menuBar"),
            ("1 hour", .forDuration(seconds: 3600), "btn_awakeDuration1h_menuBar"),
            ("2 hours", .forDuration(seconds: 7200), "btn_awakeDuration2h_menuBar"),
            ("4 hours", .forDuration(seconds: 14_400), "btn_awakeDuration4h_menuBar"),
            ("Indefinitely", .indefinitely, "btn_awakeDurationIndefinite_menuBar"),
            ("Until Active Work Finishes", .untilActiveWorkFinishes, "btn_awakeDurationUntilDone_menuBar"),
        ]
        for entry in durations {
            let subItem = taggedItem(entry.title, action: #selector(selectManualDuration(_:)), id: entry.id)
            subItem.representedObject = entry.mode
            subItem.state = awake.manualMode == entry.mode ? .on : .off
            submenu.addItem(subItem)
        }
        durationRoot.submenu = submenu
        menu.addItem(durationRoot)

        switch awake.helperState {
        case .notInstalled, .legacyHelperPresent, .installedUnreachable:
            menu.addItem(taggedItem("Enable Closed-Lid Awake…", action: #selector(enableClosedLidHelper), id: "btn_enableClosedLidHelper_menuBar"))
        case .requiresApproval:
            menu.addItem(taggedItem("Approve Closed-Lid Helper in System Settings…", action: #selector(approveClosedLidHelper), id: "btn_approveClosedLidHelper_menuBar"))
        case .ready:
            let lidToggle = taggedItem("Keep Awake When Lid Closed", action: #selector(toggleClosedLidEnabled), id: "chk_closedLidAwake_menuBar")
            lidToggle.state = settings.closedLidEnabled ? .on : .off
            menu.addItem(lidToggle)
        }

        let autoToggle = taggedItem("Auto-Awake During Active Work", action: #selector(toggleAutoAwakeActiveWork), id: "chk_autoAwakeActiveWork_menuBar")
        autoToggle.state = settings.autoAwakeOnActiveWork ? .on : .off
        menu.addItem(autoToggle)

        menu.addItem(taggedItem("Power & Awake Settings…", action: #selector(openAwakeSettings), id: "btn_openAwakeSettings_menuBar"))
        menu.addItem(.separator())
    }

    private func updateStatusItemAppearance(_ status: AwakeStatusSnapshot) {
        let dotColor: NSColor?
        let tip: String
        if status.hasKernelDrift {
            dotColor = KouenChrome.current.danger
            tip = "Kouen — SleepDisabled stuck = 1 (click to reset)"
        } else if status.helperState == .requiresApproval {
            dotColor = NSColor(KouenDesign.Colors.SUI.warning)
            tip = "Kouen — Closed-Lid helper waiting for System Settings approval"
        } else if !status.pauseReasons.isEmpty && status.idleSleepHeld {
            dotColor = NSColor(KouenDesign.Colors.SUI.warning)
            tip = "Kouen — Idle awake active; closed-lid paused"
        } else if status.closedLidLeaseHeld {
            dotColor = KouenChrome.current.success
            tip = "Kouen — Closed-lid awake active"
        } else if status.idleSleepHeld {
            dotColor = KouenChrome.current.idleStatus
            tip = "Kouen — Idle awake active"
        } else {
            dotColor = nil
            tip = "Kouen — sessions & agents"
        }

        statusItem.button?.toolTip = tip
        if let dotColor {
            statusDotLayer?.fillColor = dotColor.cgColor
            statusDotLayer?.isHidden = false
        } else {
            statusDotLayer?.isHidden = true
        }
    }

    static func formatStatusLine(_ status: AwakeStatusSnapshot) -> String {
        let helperText: String
        switch status.helperState {
        case .ready: helperText = status.closedLidLeaseHeld ? "Closed-Lid Active" : "Closed-Lid Ready"
        case .requiresApproval: helperText = "Needs Approval"
        case .installedUnreachable: helperText = "Helper Unreachable"
        case .legacyHelperPresent: helperText = "Legacy Helper Needs Upgrade"
        case .notInstalled: helperText = "Helper Not Installed"
        }
        let idleText = status.idleSleepHeld ? "Awake Active" : "Sleeping Normally"
        return "\(idleText) · \(helperText)"
    }

    static func formatWarningLine(_ status: AwakeStatusSnapshot) -> String? {
        if status.hasKernelDrift {
            return "Warning: Kernel SleepDisabled stuck ON without lease"
        }
        guard let reason = status.pauseReasons.first else { return nil }
        switch reason {
        case .thermalSerious: return "Closed-lid paused: thermal pressure (\(status.thermalStateLabel))"
        case .thermalCritical: return "Emergency pause: critical thermal pressure"
        case .batteryLow:
            let pct = status.batteryPercent.map { "\($0)%" } ?? "low"
            return "Closed-lid paused: battery \(pct)"
        case .batteryOnUnpluggedACOnly: return "Closed-lid paused: AC power required"
        case .helperRequiresApproval: return "Approve helper in System Settings → Login Items"
        case .helperUnreachable: return "Helper installed but unreachable"
        case .helperNotInstalled, .userDisabledClosedLid: return nil
        }
    }

    @objc private func toggleManualAwake() {
        let next: ManualAwakeMode = awakeStatusProvider().manualMode == .off ? .indefinitely : .off
        Task { @MainActor in
            await AwakeCoordinator.shared.setManualAwake(next)
        }
    }

    @objc private func selectManualDuration(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? ManualAwakeMode else { return }
        Task { @MainActor in
            await AwakeCoordinator.shared.setManualAwake(mode)
        }
    }

    @objc private func enableClosedLidHelper() {
        Task { @MainActor in
            _ = await SleepHelperInstaller.shared.installOrEnable()
            await AwakeCoordinator.shared.refreshNow()
        }
    }

    @objc private func approveClosedLidHelper() {
        SleepHelperInstaller.shared.openApprovalSettings()
    }

    @objc private func toggleClosedLidEnabled() {
        Task { @MainActor in
            await AwakeCoordinator.shared.updateAwakeSettings { $0.closedLidEnabled.toggle() }
        }
    }

    @objc private func toggleAutoAwakeActiveWork() {
        Task { @MainActor in
            await AwakeCoordinator.shared.updateAwakeSettings { $0.autoAwakeOnActiveWork.toggle() }
        }
    }

    @objc private func resetStuckSleepDisabled() {
        Task { @MainActor in
            await AwakeCoordinator.shared.resetStuckSleepDisabled()
        }
    }

    @objc private func openAwakeSettings() {
        SettingsWindowController.show(page: SettingsRootView.Page.advanced.rawValue)
    }

    @objc private func openKouen() { bringToFront() }

    private func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where window.canBecomeMain && !(window is NSPanel) {
            window.makeKeyAndOrderFront(nil)
            return
        }
    }

    // MARK: - Status-item mark (a minimal "K" glyph, as a template)

    /// A simplified Kouen "K" monogram, drawn as strokes so it stays legible at
    /// menu-bar size — the full tree/leaves brand mark (`KouenLogo.png`) turns
    /// into an illegible blob once scaled down to ~17pt.
    static func markImage(pointSize: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: pointSize, height: pointSize), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let viewBox: CGFloat = 100
            let scale = min(rect.width, rect.height) / viewBox
            var transform = CGAffineTransform(
                translationX: rect.minX + (rect.width - viewBox * scale) / 2,
                y: rect.minY + (rect.height - viewBox * scale) / 2
            ).scaledBy(x: scale, y: scale)

            let path = CGMutablePath()
            path.move(to: CGPoint(x: 26, y: 15))
            path.addLine(to: CGPoint(x: 26, y: 85))
            path.move(to: CGPoint(x: 26, y: 50))
            path.addLine(to: CGPoint(x: 78, y: 85))
            path.move(to: CGPoint(x: 26, y: 50))
            path.addLine(to: CGPoint(x: 78, y: 15))

            guard let scaled = path.copy(using: &transform) else { return false }
            ctx.addPath(scaled)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(16 * scale)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            return true
        }
        image.isTemplate = true
        return image
    }
}
