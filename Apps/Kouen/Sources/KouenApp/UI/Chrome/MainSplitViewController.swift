import AppKit
import KouenCore
import KouenGit
import QuartzCore
import os

@MainActor
final class MainSplitViewController: NSViewController {
    /// ponytail: 4th distinct Cmd+\ regression in this file (keyWindow resolution,
    /// zero-delta trap, placement desync x2, persisted-zero-width) — these lines exist
    /// so the next one leaves real state in Console.app instead of another guessing pass.
    private let sidebarLog = Logger(subsystem: "com.vit129.kouen", category: "sidebar")
    private let split = NSSplitView()
    private var sidebar: KouenSidebarPanelViewController!
    private var content: ContentAreaViewController!
    var contentVC: ContentAreaViewController { content }
    private let statusLine = StatusLineView()
    /// 1px hairline along the inner edge of the sidebar — adds quiet definition
    /// between sidebar/terminal without resorting to a draggable divider line.
    private let edgeDivider = NSView()
    /// Bumped each time a sidebar collapse/expand starts so any in-flight animation
    /// frame bails out — prevents two toggles from fighting over the divider position.
    private var sidebarAnimToken = 0
    private var sidebarDisplayLink: CADisplayLink?
    private var sidebarDisplayLinkTarget: DisplayLinkTarget?
    private var sidebarWidthSaveWorkItem: DispatchWorkItem?
    private var sidebarVisibilitySaveWorkItem: DispatchWorkItem?
    private var sidebarWidthConstraint: NSLayoutConstraint?
    private var sidebarHorizontalConstraint: NSLayoutConstraint?
    private let headerGroup = NSView()
    private let appTitleLabel = NSTextField(labelWithString: Bundle.main.bundleIdentifier == "com.vit129.kouen.preview" ? "Kouen Preview" : "Kouen")
    private let sidebarToggle = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
    private let previousSessionButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
    private let nextSessionButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
    let searchButton = SoftIconButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
    private var headerGroupLeadingConstraint: NSLayoutConstraint?
    // params valid while sidebarDisplayLink is non-nil
    private var _sidebarStart: CGFloat = 0
    private var _sidebarTarget: CGFloat = 0
    private var _sidebarT0: CFTimeInterval = 0
    private var _sidebarVisible: Bool = false
    private var didApplyInitialSidebarState = false
    /// Owned (not a singleton) so collapse state is per-window. Carries the
    /// `allowFullCollapse` flag the divider min-coordinate reads.
    private let splitDelegate = SplitChromeDelegate()

    override func loadView() {
        sidebar = KouenSidebarPanelViewController()
        content = ContentAreaViewController()
        // The root contentView must stay a plain, NON-layer-backed NSView. A plain NSView
        // draws nothing (transparent by default), so the window blur shows through — but it
        // is *not* layer-backed, so the window server rounds the frame + CGS background blur
        // together. Calling `makeClear` here would set `wantsLayer` and
        // layer-back the whole window, which clips the blur to a rectangle and leaves a dark
        // compositing seam at the rounded edge. See MainWindowController.applyTransparency.
        view = NSView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        split.isVertical = true
        split.dividerStyle = .thin
        // No autosaveName: visibility lives in `settings.sidebarVisible` and is
        // re-applied on load; an autosaved divider width would restore a stale
        // collapsed state and fight the settings-driven restore.
        split.delegate = splitDelegate
        splitDelegate.onResize = { [weak self] in self?.handlePotentialUserSidebarResize() }

        // Container is a transparent wrapper so the sidebar.view's own chrome
        // backdrop is the only one in play. Stacking two ChromeBackdrops (one
        // here, one in KouenSidebarPanelViewController.loadView) doubled up
        // the glass+tint and shifted the sidebar's perceived tint relative to
        // the terminal side — making the top of the window read as a darker
        // strip even though both regions request the same theme color.
        let sidebarContainer = NSView()
        KouenDesign.makeClear(sidebarContainer)
        sidebarContainer.layer?.masksToBounds = true
        splitDelegate.sidebarPanel = sidebarContainer
        sidebar.view.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainer.addSubview(sidebar.view)

        let initialPersistedWidth = SplitChromeDelegate.restingSidebarWidth
        let widthConstraint = sidebar.view.widthAnchor.constraint(equalToConstant: initialPersistedWidth)
        self.sidebarWidthConstraint = widthConstraint

        let sidebarOnRight = SessionCoordinator.shared.settings.sidebarOnRight
        let horizontalConstraint: NSLayoutConstraint
        if sidebarOnRight {
            horizontalConstraint = sidebar.view.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor)
        } else {
            horizontalConstraint = sidebar.view.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor)
        }
        self.sidebarHorizontalConstraint = horizontalConstraint

        NSLayoutConstraint.activate([
            sidebar.view.topAnchor.constraint(equalTo: sidebarContainer.topAnchor),
            sidebar.view.bottomAnchor.constraint(equalTo: sidebarContainer.bottomAnchor),
            widthConstraint,
            horizontalConstraint,
        ])
        if sidebarOnRight {
            split.addSubview(content.view)
            split.addSubview(sidebarContainer)
        } else {
            split.addSubview(sidebarContainer)
            split.addSubview(content.view)
        }
        addChild(sidebar)
        addChild(content)
        if sidebar.isTreeInSidePanel { sidebar.moveListsToSidePanel(of: content) }
        split.translatesAutoresizingMaskIntoConstraints = false
        // Layer-back the split so the terminal's CAMetalLayer islands are contained within
        // split.layer rather than promoted to the window CA root as separate islands.
        // Without this, dynamically-added terminal Metal layers land above statusLine.layer
        // in the window-root CA compositor (later insertion = higher z), hiding the status bar.
        // With split.layer in play, split.layer vs statusLine.layer ordering follows subview
        // insertion order (split first → statusLine on top), which is correct.
        KouenDesign.makeClear(split)
        statusLine.translatesAutoresizingMaskIntoConstraints = false
        edgeDivider.wantsLayer = true
        edgeDivider.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(split)
        view.addSubview(statusLine)
        view.addSubview(edgeDivider)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: view.topAnchor),
            split.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: statusLine.topAnchor),

            statusLine.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusLine.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusLine.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            edgeDivider.topAnchor.constraint(equalTo: view.topAnchor),
            edgeDivider.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            edgeDivider.widthAnchor.constraint(equalToConstant: KouenDesign.Divider.thickness),
        ])
        updateEdgeDividerConstraints(sidebarContainer: sidebarContainer)
        setupSidebarToggle()

        let settings = SessionCoordinator.shared.settings
        if settings.sidebarCollapsedOnLaunch || !settings.sidebarVisible {
            sidebarContainer.isHidden = true
            edgeDivider.isHidden = true
        }
        updateContentLeadingInset()

        edgeDivider.layer?.backgroundColor = resolvedDividerColor().cgColor

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(snapshotChanged),
            name: NotificationBus.shared.snapshotChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowFullScreenStateChanged),
            name: NSWindow.didEnterFullScreenNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowFullScreenStateChanged),
            name: NSWindow.didExitFullScreenNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(openFilePreviewFromTerminal(_:)),
            name: Notification.Name("KouenOpenFilePreview"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(openFilePreviewForceEditFromBrowser(_:)),
            name: Notification.Name("KouenOpenFilePreviewForceEdit"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(openURLInBrowserPaneFromTerminal(_:)),
            name: Notification.Name("KouenOpenInBrowserPaneURL"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(revealFileInTreeFromTerminal(_:)),
            name: Notification.Name("KouenRevealFileInTree"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOpenDiffViewFromNotification(_:)),
            name: .kouenOpenDiffView,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sidebarPlacementSettingChanged),
            name: Notification.Name("KouenSidebarPlacementChanged"),
            object: nil
        )
        // Moving the window to a display with a different scale/size (or a plain resize)
        // makes NSSplitView redistribute subview widths. With the sidebar collapsed
        // (isHidden, width 0) but idle (allowFullCollapse == false), that redistribution
        // used to reassert the ~200pt drag floor and pull the divider back in even though
        // nothing is drawn there. isSubviewCollapsed + the hidden-aware constrain floors
        // below are the real fix; this is a defensive backstop that re-zeroes the width
        // if a redistribution still slips through.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidChangeScreen),
            name: NSWindow.didChangeScreenNotification,
            object: nil
        )
    }

    @objc private func windowDidChangeScreen(_ note: Notification) {
        guard let window = note.object as? NSWindow, window === view.window else { return }
        guard let panel = sidebarContainerView, panel.isHidden else { return }
        setSidebarWidth(0)
    }

    /// Settings window changed `sidebarOnRight` directly (bypassing `toggleSidebarPosition()`,
    /// which flips the flag AND reorders the NSSplitView subviews together). Resync this
    /// window's physical layout to match, or the next sidebar toggle animates the wrong view.
    @objc private func sidebarPlacementSettingChanged(_ note: Notification) {
        updateSidebarPlacement()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewDidLayout() {
        super.viewDidLayout()
        // AppKit runs several layout passes on window construction before it's ever
        // shown — at that point the window is still pinned to `minSize` (480x400),
        // not its real launch frame; the real frame lands a few passes later, once
        // the window actually becomes visible. Applying the initial sidebar state
        // (or letting the first Cmd+\ toggle run) against that transient size races
        // the window's own resize-to-real-size, and the two `setPosition` writers can
        // leave the divider at a stale width — content squeezed to sidebar width, the
        // untouched sidebar showing blank. Wait for the window to actually be visible.
        guard view.window?.isVisible == true else { return }
        if !didApplyInitialSidebarState && split.bounds.width > 0 {
            didApplyInitialSidebarState = true
            applyInitialSidebarState()
        }
    }

    private func applyInitialSidebarState() {
        let settings = SessionCoordinator.shared.settings
        if settings.sidebarCollapsedOnLaunch {
            // Keep `sidebarVisible` in sync with the forced-collapsed state so the
            // first `toggleSidebar()` (e.g. user expanding the sidebar after launch)
            // computes `!false -> true` and actually shows it. Without this, a stale
            // `sidebarVisible == true` from a previous session makes the first toggle
            // collapse (no-op) instead of expand.
            SessionCoordinator.shared.settings.sidebarVisible = false
            applySidebarVisibility(false, animated: false)
        } else {
            applySidebarVisibility(settings.sidebarVisible, animated: false)
        }
    }

    @objc private func openFilePreviewFromTerminal(_ notification: Notification) {
        guard let rawPath = notification.userInfo?["path"] as? String else { return }
        // The terminal surface's own OSC-7 cwd tracking can be nil or stale (e.g. a
        // non-interactive agent subprocess that never emits OSC 7), so a raw candidate that
        // doesn't exist as-is gets a second, authoritative resolution attempt here — same
        // workbench-cwd + fuzzy-path fallback vi `:e` uses.
        let resolvedPath = FileManager.default.fileExists(atPath: rawPath)
            ? rawPath
            : contentVC.resolveTerminalLinkPath(rawPath)
        guard let path = resolvedPath else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              // Don't open executables (.app, .command, etc.) — security
              !path.hasSuffix(".app"), !path.hasSuffix(".command"), !path.hasSuffix(".tool")
        else { return }
        // A folder has no preview: show it in the Files tree (re-rooted if it is in another project).
        if isDirectory.boolValue {
            if !sidebar.isTreeInSidePanel { setSidebarVisible(true, animated: true) }
            sidebar.selectFilesTab(revealPath: path)
            return
        }
        // HTML files open in the browser pane, not file preview
        if path.hasSuffix(".html") || path.hasSuffix(".htm") {
            NotificationCenter.default.post(
                name: Notification.Name("KouenOpenInBrowserPaneURL"),
                object: nil,
                userInfo: ["url": URL(fileURLWithPath: path)]
            )
            return
        }
        contentVC.openFileTab(path: path)
        if !sidebar.isTreeInSidePanel { setSidebarVisible(true, animated: true) }
        sidebar.selectFilesTab(revealPath: path)
    }

    /// Same as `openFilePreviewFromTerminal` but never redirects `.html`/`.htm` back into
    /// the browser pane — this is the browser pane's own "View Source" button asking to
    /// leave the rendered page and land in the file editor, so the html→browser bounce
    /// that route normally applies would just send it right back where it came from.
    @objc private func openFilePreviewForceEditFromBrowser(_ notification: Notification) {
        guard let path = notification.userInfo?["path"] as? String else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else { return }
        contentVC.openFileTab(path: path)
        if !sidebar.isTreeInSidePanel { setSidebarVisible(true, animated: true) }
        sidebar.selectFilesTab(revealPath: path)
    }

    @objc private func revealFileInTreeFromTerminal(_ notification: Notification) {
        guard let rawPath = notification.userInfo?["path"] as? String else { return }
        let resolvedPath = FileManager.default.fileExists(atPath: rawPath)
            ? rawPath
            : contentVC.resolveTerminalLinkPath(rawPath)
        guard let path = resolvedPath else { return }
        sidebar.revealFileInTreeQuietly(path: path)
    }

    @objc private func openURLInBrowserPaneFromTerminal(_ notification: Notification) {
        guard let url = notification.userInfo?["url"] as? URL else { return }
        SessionCoordinator.shared.splitPaneCoordinator.openBrowserPane(url: url, direction: .horizontal)
    }

    @objc private func handleOpenDiffViewFromNotification(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let cwd = userInfo["cwd"] as? String else { return }
        let branch = userInfo["branch"] as? String ?? "HEAD"
        let base = userInfo["base"] as? String ?? "main"
        Task.detached(priority: .userInitiated) { [weak self] in
            let diff = GitRunner.shared.executeOutput(["diff", "--stat", "--patch", "\(base)...\(branch)"], in: cwd) ?? ""
            let content = diff.isEmpty ? (GitRunner.shared.executeOutput(["diff", "--stat", "--patch", "HEAD"], in: cwd) ?? "") : diff
            let safeName = "\(branch.replacingOccurrences(of: "/", with: "_"))_vs_\(base)"
            let tmpDir = NSTemporaryDirectory() + "kouen-diff/"
            GitTemporaryFiles.createDirectory(atPath: tmpDir)
            let tmpPath = tmpDir + "\(safeName).diff"
            try? GitTemporaryFiles.write(content, to: tmpPath)
            await MainActor.run {
                self?.contentVC.openFileTab(path: tmpPath)
            }
        }
    }

    /// Resolve the divider line color: user override (`settings.dividerHex`) wins; otherwise
    /// a quiet near-background hairline — `#1E1E1E` on dark themes (the default look), and the
    /// theme's border on light themes (where a near-black line would read as a hard rule).
    private func resolvedDividerColor() -> NSColor {
        if let hex = SessionCoordinator.shared.settings.dividerHex, let color = NSColor.fromHex(hex) {
            return color
        }
        // Match the visibility of the terminal pane-split divider (KouenSplitView)
        // rather than the faint `.border` hairline previously used here.
        return KouenChrome.current.paneDivider
    }

    func previewExternalFile(path: String) {
        sidebar.openExternalFile(path: path)
    }

    struct ChromeSignature: Equatable {
        let themeName: String
        let isDark: Bool
        let backgroundOpacity: Float
        let backgroundBlur: Int
        let transparentTitlebar: Bool
        let windowBorderHex: String?
        let windowBorderOpacity: Float
        let dividerHex: String?
        let statusLineHex: String?
        let lightThemeName: String?
        let darkThemeName: String?
        let customBackgroundHex: String?
        let customForegroundHex: String?
        let customCursorHex: String?
        let agentColorOverrides: [String: String]
        let appearanceName: String?

        @MainActor
        static func current(window: NSWindow?) -> ChromeSignature {
            make(
                settings: SessionCoordinator.shared.settings,
                themeName: SessionCoordinator.shared.snapshot.themeName,
                isDark: KouenChrome.current.isDark,
                appearanceName: window?.effectiveAppearance.name.rawValue
            )
        }

        static func make(
            settings: KouenSettings, themeName: String, isDark: Bool, appearanceName: String?
        ) -> ChromeSignature {
            ChromeSignature(
                themeName: themeName,
                isDark: isDark,
                backgroundOpacity: settings.backgroundOpacity,
                backgroundBlur: settings.backgroundBlur,
                transparentTitlebar: settings.transparentTitlebar,
                windowBorderHex: settings.windowBorderHex,
                windowBorderOpacity: settings.windowBorderOpacity,
                dividerHex: settings.dividerHex,
                statusLineHex: settings.statusLineHex,
                lightThemeName: settings.lightThemeName,
                darkThemeName: settings.darkThemeName,
                customBackgroundHex: settings.customBackgroundHex,
                customForegroundHex: settings.customForegroundHex,
                customCursorHex: settings.customCursorHex,
                agentColorOverrides: settings.agentColorOverrides,
                appearanceName: appearanceName
            )
        }
    }

    private var lastAppliedChromeSignature: ChromeSignature?

    func applyChrome() {
        // Never `makeClear(view)` here: the root contentView must stay non-layer-backed
        // (see loadView) so the window stays rounded with no dark perimeter seam. It is
        // transparent already; there is nothing to repaint on it.
        if let sidebarContainer = sidebarContainerView {
            // Keep this transparent — the sidebar view inside owns the chrome. This is a
            // child layer-backing island and does not affect the root's backing.
            KouenDesign.makeClear(sidebarContainer)
        }
        edgeDivider.layer?.backgroundColor = resolvedDividerColor().cgColor
        appTitleLabel.textColor = KouenDesign.chrome.textSecondary
        sidebar.applyChromeColors()
        content.applyChrome()
        statusLine.applyChrome()
        // Tell the window controller once to repaint the window bg with the (possibly
        // new) chrome color × opacity.
        (view.window?.windowController as? MainWindowController)?.applyTransparency()
        updateContentLeadingInset()
        lastAppliedChromeSignature = ChromeSignature.current(window: view.window)
    }

    @objc private func snapshotChanged(_ note: Notification) {
        guard note.userInfo?["payload"] is SnapshotChangedPayload else { return }
        let payload = note.snapshotPayload
        let metadataOnly = payload.metadataOnly
        if payload.chromeChanged {
            let signature = ChromeSignature.current(window: view.window)
            if signature != lastAppliedChromeSignature {
                // Cross-dissolve the chrome (theme switch) instead of a hard color pop.
                // Re-arming the flag per cascade means rapid successive switches just
                // restart the fade rather than queueing.
                ChromeBackdrop.crossfadeNextUpdate = true
                if let windowController = view.window?.windowController as? MainWindowController {
                    windowController.applyChrome()
                } else {
                    applyChrome()
                }
                ChromeBackdrop.crossfadeNextUpdate = false
            } else {
                // Layout settings (sidebar side, tab bar height) also arrive through snapshots.
                updateContentLeadingInset()
                content.updateTrafficLightClearance()
            }
        }
        if metadataOnly {
            sidebar.refreshMetadata()
            content.refreshTabBarMetadata()
        } else {
            sidebar.reload()
            content.reloadTabBar()
        }
        updateWindowTitle()
    }

    private func updateWindowTitle() {
        let snap = SessionCoordinator.shared.snapshot
        view.window?.title = snap.activeWorkspace.map { "Kouen — \($0.name)" } ?? "Kouen"
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if !didApplyInitialSidebarState {
            didApplyInitialSidebarState = true
            applyInitialSidebarState()
        }
        updateContentLeadingInset()
    }

    @objc private func windowFullScreenStateChanged(_ note: Notification) {
        guard let window = note.object as? NSWindow, window === view.window else { return }
        updateContentLeadingInset()
    }

    func setSidebarVisible(_ visible: Bool) {
        setSidebarVisible(visible, animated: false)
    }

    func setSidebarVisible(_ visible: Bool, animated: Bool) {
        SessionCoordinator.shared.settings.sidebarVisible = visible
        sidebarVisibilitySaveWorkItem?.cancel()
        let work = DispatchWorkItem { [sidebarLog] in
            do {
                try SessionCoordinator.shared.settings.save()
            } catch {
                sidebarLog.debug("setSidebarVisible save failed: \(String(describing: error))")
            }
        }
        sidebarVisibilitySaveWorkItem = work
        if animated {
            // Save after animation settles so disk I/O does not contend with the slide animation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        } else {
            DispatchQueue.main.async(execute: work)
        }
        applySidebarVisibility(visible, animated: animated)
    }

    /// Collapse/expand the sidebar. `NSSplitView.setPosition` is not animatable via the
    /// animator proxy, so for a genuinely fluid slide we drive the divider ourselves
    /// with an eased per-frame stepper. A token cancels any in-flight animation.
    ///
    /// `allowFullCollapse` is set on the delegate for the whole move so the divider's
    /// min-coordinate drops to 0 (it's 200 at rest, so a *user drag* can't shrink the
    /// sidebar to an unusable sliver — but a programmatic collapse must reach 0).
    private func applySidebarVisibility(_ visible: Bool, animated: Bool) {
        sidebarAnimToken &+= 1
        if !visible { sidebar.sidebarListModel.isSidebarVisible = false }
        // Clamp to the same floor `SplitChromeDelegate` enforces on user drags — a
        // persisted width below it (e.g. `sidebarWidth: 0` from a stuck-collapse write,
        // see cmd-backslash-sidebar-zero-width) makes `target == 0` for both directions,
        // so the zero-delta guard below always early-exits and the toggle looks dead.
        let persistedWidth = SplitChromeDelegate.restingSidebarWidth
        let target = visible ? persistedWidth : 0
        splitDelegate.allowFullCollapse = true
        sidebarLog.debug("applySidebarVisibility visible=\(visible) animated=\(animated) persistedWidth=\(persistedWidth) target=\(target) totalWidth=\(self.split.bounds.width) sidebarOnRight=\(SessionCoordinator.shared.settings.sidebarOnRight)")
        guard animated, let panel = sidebarContainerView else {
            let panel = sidebarContainerView
            panel?.isHidden = false              // unhide so setPosition can size it to 0
            let hosts = content.collectTerminalHosts()
            hosts.values.forEach { $0.setPresentsWithTransaction(true) }
            setSidebarWidth(target)
            hosts.values.forEach { $0.setPresentsWithTransaction(false) }
            panel?.isHidden = !visible
            if visible { panel?.layoutSubtreeIfNeeded() }
            sidebar.sidebarListModel.isSidebarVisible = visible
            splitDelegate.allowFullCollapse = false
            edgeDivider.isHidden = !visible
            updateContentLeadingInset()
            sidebarLog.debug("applySidebarVisibility unanimated path done panelHidden=\(panel?.isHidden ?? true)")
            return
        }

        // Kill any in-flight animation before reading panel.frame.width.
        // Without this, a zero-delta early-exit returns without replacing sidebarDisplayLink,
        // leaving the old link running with stale _sidebarVisible — causing the sidebar to
        // collapse even when the user requested expand.
        sidebarDisplayLink?.invalidate()
        sidebarDisplayLink = nil
        sidebarDisplayLinkTarget = nil

        // Unhide before the slide so the panel is visible as it shrinks/grows.
        panel.isHidden = false
        // Show/hide the inner hairline immediately so it never strands over the terminal.
        edgeDivider.isHidden = !visible
        let start = panel.frame.width
        guard abs(target - start) > 0.5 else {
            sidebarLog.debug("applySidebarVisibility zero-delta guard fired start=\(start) target=\(target) — no animation, jumping directly")
            setSidebarWidth(target)
            if !visible { panel.isHidden = true }
            sidebar.sidebarListModel.isSidebarVisible = visible
            splitDelegate.allowFullCollapse = false
            updateContentLeadingInset()
            return
        }
        sidebarLog.debug("applySidebarVisibility starting animation start=\(start) target=\(target)")
        _sidebarStart = start
        _sidebarTarget = target
        _sidebarT0 = 0 // Latches on the first display link callback so scheduling delay never eats duration
        _sidebarVisible = visible
        sidebarWidthConstraint?.constant = persistedWidth
        setContentLeadingInset(forSidebarWidth: start)

        let capturedToken = sidebarAnimToken
        let targetHelper = DisplayLinkTarget { [weak self] _ in
            self?.animateSidebar(from: self?._sidebarStart ?? start,
                                 to: self?._sidebarTarget ?? target,
                                 visible: self?._sidebarVisible ?? visible,
                                 token: capturedToken)
        }
        sidebarDisplayLinkTarget = targetHelper
        let link = view.displayLink(target: targetHelper, selector: #selector(DisplayLinkTarget.fire(_:)))
        let maxFPS = Float(view.window?.screen?.maximumFramesPerSecond ?? 120)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: max(60, maxFPS), preferred: max(60, maxFPS))
        link.add(to: RunLoop.main, forMode: RunLoop.Mode.common)
        sidebarDisplayLink = link
    }

    private func animateSidebar(from start: CGFloat, to target: CGFloat, visible: Bool, token: Int) {
        guard token == sidebarAnimToken, let panel = sidebarContainerView else { return }
        let now = CACurrentMediaTime()
        if _sidebarT0 == 0 {
            _sidebarT0 = now
        }
        // 0.20s ease-out quart (own constant, not KouenDesign.Motion.fast — that token is
        // shared by ~15 other UI animations, and this tuning is sidebar-slide-specific).
        // The 0.16s cubic curve (2026-09-19 lag fix) killed real input lag, but 160ms end to
        // end still reads as a snap rather than a glide — measured 170-195ms actual via
        // sidebarLog telemetry, confirming the mechanism itself has no drops/stutter, just a
        // duration/curve too fast to perceive as fluid. Quart (n=4) keeps the same near-instant
        // initial velocity (no reintroduced lag) but decelerates more gradually into the stop.
        let duration: TimeInterval = 0.20
        let raw = min(1, max(0, (now - _sidebarT0) / duration))
        let eased = 1 - pow(1 - raw, 4)
        let width = start + (target - start) * CGFloat(eased)
        // Drive the divider inside a transaction with implicit actions OFF.
        // Direct frame assignments in setSidebarWidth keep the divider and backdrop in sync.
        // We deliberately avoid split.layout() here to prevent cascading NSHostingView layout
        // passes on every animation frame.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setSidebarWidth(width, isAnimating: true)
        CATransaction.commit()
        // Track the CURRENT interpolated width every frame, not just at start/end.
        // `applySidebarVisibility` only sets this once for `start` before the slide begins, so on
        // a close it froze at inset=0 (computed from the start width, 320) for the whole slide —
        // the content pane's tab bar then rendered flush left with zero inset while the pane
        // itself was sliding to cover the fixed top-left header cluster (title/sidebar-toggle/
        // prev-next-session buttons), then snapped to the correct full inset only on completion.
        // That "content covers the header, then jumps back" was the bug — not the duration/curve.
        setContentLeadingInset(forSidebarWidth: width)
        if raw >= 1 {
            sidebarDisplayLink?.invalidate()
            sidebarDisplayLink = nil
            sidebarDisplayLinkTarget = nil
            if !visible {
                panel.isHidden = true
            } else {
                // NSHostingViews (SwiftUI) that started at zero width may not have had a
                // valid layout pass — force one once the panel is at its final open geometry.
                panel.layoutSubtreeIfNeeded()
            }
            sidebar.sidebarListModel.isSidebarVisible = visible
            splitDelegate.allowFullCollapse = false   // restore the 200pt drag floor
            split.needsDisplay = true
            updateContentLeadingInset()
            sidebarLog.debug("animateSidebar completed width=\(target) visible=\(visible)")
            return
        }
        // Display link fires next frame — no asyncAfter needed.
    }

    private var isWindowFullScreen: Bool {
        view.window?.styleMask.contains(.fullScreen) ?? false
    }

    private var effectiveHeaderLeading: CGFloat {
        isWindowFullScreen ? 14 : 76
    }

    /// The app's name with its gap. The session-first title bar names the session instead.
    private var appTitleWidth: CGFloat {
        SidebarSessionRowMenu.sessionFirstAtLaunch ? 0 : ceil(appTitleLabel.intrinsicContentSize.width) + 6
    }

    private var collapsedTabBarInset: CGFloat {
        // title label + sidebar/history toggles + 6pt gaps.
        // +84 = previous, next and search buttons (26pt each + 2pt gap, ×3) — without
        // this, the collapsed-sidebar tab bar's leading inset stays too narrow and slides on top
        // of the last button, covering it and stealing its clicks.
        effectiveHeaderLeading + appTitleWidth + 26 + 28 + 84 + 12
    }

    /// Inset the tab bar by however much of the top-left header group the sidebar doesn't cover:
    /// full inset at width 0, none once the sidebar is wider than the header group.
    private func setContentLeadingInset(forSidebarWidth width: CGFloat) {
        if SessionCoordinator.shared.settings.sidebarOnRight {
            content.setTabBarLeadingInset(collapsedTabBarInset)
        } else {
            // Only the part of the header group that sticks out past the sidebar needs clearing.
            content.setTabBarLeadingInset(max(0, collapsedTabBarInset - width))
        }
    }

    private func updateContentLeadingInset() {
        headerGroupLeadingConstraint?.constant = effectiveHeaderLeading
        let visible = SessionCoordinator.shared.settings.sidebarVisible && !(sidebarContainerView?.isHidden ?? true)
        if SessionCoordinator.shared.settings.sidebarOnRight {
            content.setTabBarLeadingInset(collapsedTabBarInset)
        } else {
            content.setTabBarLeadingInset(max(0, collapsedTabBarInset - (visible ? sidebarContainerView?.frame.width ?? 0 : 0)))
        }
        sidebar.updateTrafficLightClearance()
        content.updateTrafficLightClearance()
        updateSidebarToggleIcon()
    }

    /// Pops up the notifications dropdown. Works regardless of sidebar visibility.
    func showNotificationsDropdown() {
        sidebar.showNotificationsDropdown()
    }

    /// Toggles sidebar visibility (⌘\).
    private func setupSidebarToggle() {
        headerGroup.translatesAutoresizingMaskIntoConstraints = false
        headerGroup.wantsLayer = true
        headerGroup.layer?.zPosition = 1000

        appTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        appTitleLabel.font = .systemFont(ofSize: 12, weight: .bold)
        appTitleLabel.textColor = KouenDesign.chrome.textSecondary
        appTitleLabel.isEditable = false
        appTitleLabel.isSelectable = false
        appTitleLabel.drawsBackground = false
        appTitleLabel.isBezeled = false
        appTitleLabel.isHidden = SidebarSessionRowMenu.sessionFirstAtLaunch

        sidebarToggle.target = self
        sidebarToggle.action = #selector(toggleSidebarButtonClicked)
        sidebarToggle.translatesAutoresizingMaskIntoConstraints = false
        sidebarToggle.setAccessibilityIdentifier("btn_toggleSidebar_mainWindow")

        // Target is MenuTarget.shared, not self — same selector the "Previous/Next Session" menu
        // items (and ⌘⇧[ / ⌘⇧]) already use, so the < > buttons are the exact same list-order
        // cycle through open sessions, not a second implementation to keep in sync.
        previousSessionButton.target = MenuTarget.shared
        previousSessionButton.action = #selector(MenuTarget.previousSession)
        previousSessionButton.translatesAutoresizingMaskIntoConstraints = false
        previousSessionButton.setSymbol("chevron.left", accessibilityDescription: "Previous Session", pointSize: 12, weight: .medium)
        previousSessionButton.toolTip = "Previous Session (⌘⇧[)"

        nextSessionButton.target = MenuTarget.shared
        nextSessionButton.action = #selector(MenuTarget.nextSession)
        nextSessionButton.translatesAutoresizingMaskIntoConstraints = false
        nextSessionButton.setSymbol("chevron.right", accessibilityDescription: "Next Session", pointSize: 12, weight: .medium)
        nextSessionButton.toolTip = "Next Session (⌘⇧])"

        searchButton.target = self
        searchButton.action = #selector(searchButtonClicked)
        searchButton.translatesAutoresizingMaskIntoConstraints = false
        searchButton.setSymbol("magnifyingglass", accessibilityDescription: "Search Everything", pointSize: 12, weight: .medium)
        searchButton.toolTip = "Search Everything (\(BannerShortcutRegistry.commandPalette.displayKey))"
        searchButton.setAccessibilityIdentifier("btn_search_mainWindow")

        headerGroup.addSubview(appTitleLabel)
        headerGroup.addSubview(sidebarToggle)
        headerGroup.addSubview(previousSessionButton)
        headerGroup.addSubview(nextSessionButton)
        headerGroup.addSubview(searchButton)

        view.addSubview(headerGroup)

        let leading = headerGroup.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: effectiveHeaderLeading)
        headerGroupLeadingConstraint = leading

        NSLayoutConstraint.activate([
            leading,
            headerGroup.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
            headerGroup.heightAnchor.constraint(equalToConstant: 26),

            appTitleLabel.leadingAnchor.constraint(equalTo: headerGroup.leadingAnchor),
            appTitleLabel.centerYAnchor.constraint(equalTo: headerGroup.centerYAnchor),

            sidebarToggle.leadingAnchor.constraint(equalTo: headerGroup.leadingAnchor, constant: appTitleWidth),
            sidebarToggle.centerYAnchor.constraint(equalTo: headerGroup.centerYAnchor),
            sidebarToggle.widthAnchor.constraint(equalToConstant: 26),
            sidebarToggle.heightAnchor.constraint(equalToConstant: 26),


            previousSessionButton.leadingAnchor.constraint(equalTo: sidebarToggle.trailingAnchor, constant: 2),
            previousSessionButton.centerYAnchor.constraint(equalTo: headerGroup.centerYAnchor),
            previousSessionButton.widthAnchor.constraint(equalToConstant: 26),
            previousSessionButton.heightAnchor.constraint(equalToConstant: 26),

            nextSessionButton.leadingAnchor.constraint(equalTo: previousSessionButton.trailingAnchor, constant: 2),
            nextSessionButton.centerYAnchor.constraint(equalTo: headerGroup.centerYAnchor),
            nextSessionButton.widthAnchor.constraint(equalToConstant: 26),
            nextSessionButton.heightAnchor.constraint(equalToConstant: 26),

            searchButton.leadingAnchor.constraint(equalTo: nextSessionButton.trailingAnchor, constant: 2),
            searchButton.centerYAnchor.constraint(equalTo: headerGroup.centerYAnchor),
            searchButton.widthAnchor.constraint(equalToConstant: 26),
            searchButton.heightAnchor.constraint(equalToConstant: 26),
            searchButton.trailingAnchor.constraint(equalTo: headerGroup.trailingAnchor),
        ])
        updateSidebarToggleIcon()
    }

    private func updateSidebarToggleIcon() {
        let visible = SessionCoordinator.shared.settings.sidebarVisible
        let right = SessionCoordinator.shared.settings.sidebarOnRight
        sidebarToggle.setSymbol(right ? "sidebar.right" : "sidebar.left", accessibilityDescription: visible ? "Hide sidebar" : "Show sidebar", pointSize: 12, weight: .medium)
        sidebarToggle.toolTip = visible ? "Hide sidebar (⌘\\)" : "Show sidebar (⌘\\)"
        updateSidebarToggleMenu()
    }

    private func updateSidebarToggleMenu() {
        let menu = NSMenu()
        let right = SessionCoordinator.shared.settings.sidebarOnRight
        let item = NSMenuItem(
            title: right ? "Move Sidebar to Left" : "Move Sidebar to Right",
            action: #selector(toggleSidebarPositionFromMenu),
            keyEquivalent: ""
        )
        item.target = self
        menu.addItem(item)
        sidebarToggle.menu = menu
        headerGroup.menu = menu
    }

    @objc private func toggleSidebarPositionFromMenu() {
        toggleSidebarPosition()
    }

    @objc private func searchButtonClicked() {
        CommandPaletteController.present(relativeTo: view.window)
    }

    @objc private func toggleSidebarButtonClicked() {
        toggleSidebar()
    }

    func openPastSession(_ entry: PaletteHistoryEntry) { sidebar.openPastSession(entry) }

    func handOff(_ record: AgentSessionRecord, to agent: AgentKind) { sidebar.handoffAgentSession(record, targetKind: agent) }

    func pastSessions(isFresh: Bool) async -> PaletteHistory { await sidebar.pastSessions(isFresh: isFresh) }

    func teleportCloudSession() { sidebar.teleportCloudSession() }

    func searchableProjects() -> [CommandPaletteController.ProjectCandidate] { sidebar.searchableProjects() }

    func openProject(_ path: String) { sidebar.openRecentPath(path) }

    func refreshProjects() async { await sidebar.sidebarListModel.refreshProjects() }

    func showSessionHistory() {
        if sidebar.isTreeInSidePanel {
            CommandPaletteController.present(relativeTo: view.window, filter: .sessions)
            return
        }
        if sidebarContainerView?.isHidden == true || !SessionCoordinator.shared.settings.sidebarVisible {
            setSidebarVisible(true, animated: true)
        }
        sidebar.selectHistoryTab()
    }

    func toggleSidebar() {
        if !didApplyInitialSidebarState {
            didApplyInitialSidebarState = true
            applyInitialSidebarState()
        }
        let visible = SessionCoordinator.shared.settings.sidebarVisible
        sidebarLog.debug("toggleSidebar() called, currentVisible=\(visible) window=\(String(describing: self.view.window)) keyWindow=\(NSApp.keyWindow === self.view.window)")
        setSidebarVisible(!visible, animated: true)
    }

    private var edgeDividerConstraint: NSLayoutConstraint?

    private func updateEdgeDividerConstraints(sidebarContainer: NSView) {
        edgeDividerConstraint?.isActive = false
        let sidebarOnRight = SessionCoordinator.shared.settings.sidebarOnRight
        if sidebarOnRight {
            edgeDividerConstraint = edgeDivider.trailingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor)
        } else {
            edgeDividerConstraint = edgeDivider.leadingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor)
        }
        edgeDividerConstraint?.isActive = true
    }

    private var sidebarContainerIndex: Int {
        return SessionCoordinator.shared.settings.sidebarOnRight ? 1 : 0
    }

    private var sidebarContainerView: NSView? {
        let subviews = split.subviews
        guard subviews.count >= 2 else { return nil }
        return subviews[sidebarContainerIndex]
    }

    func updateSidebarPlacement() {
        let right = SessionCoordinator.shared.settings.sidebarOnRight
        sidebarLog.debug("updateSidebarPlacement called right=\(right) split.subviews.count=\(self.split.subviews.count) sidebarSuperview=\(self.sidebar.view.superview != nil)")
        guard split.subviews.count == 2, let sidebarContainer = sidebar.view.superview else {
            sidebarLog.debug("updateSidebarPlacement bailed on guard — nothing will move")
            return
        }

        let currentFirstIsSidebar = split.subviews[0] === sidebarContainer
        let needsSwap = (right && currentFirstIsSidebar) || (!right && !currentFirstIsSidebar)
        sidebarLog.debug("updateSidebarPlacement currentFirstIsSidebar=\(currentFirstIsSidebar) needsSwap=\(needsSwap)")
        if needsSwap {
            // Swap by removing just the sidebar and reinserting at the other end.
            // This preserves the content view's frame/layer state.
            let sidebarFrame = sidebarContainer.frame
            let contentFrame = content.view.frame
            sidebarContainer.removeFromSuperview()
            if right {
                split.addSubview(sidebarContainer)
            } else {
                split.addSubview(sidebarContainer, positioned: .below, relativeTo: split.subviews.first)
            }
            // Restore frames so NSSplitView doesn't zero-size either pane.
            if right {
                content.view.frame = NSRect(x: 0, y: 0, width: contentFrame.width, height: contentFrame.height)
                sidebarContainer.frame = NSRect(x: contentFrame.width, y: 0, width: sidebarFrame.width, height: sidebarFrame.height)
            } else {
                sidebarContainer.frame = NSRect(x: 0, y: 0, width: sidebarFrame.width, height: sidebarFrame.height)
                content.view.frame = NSRect(x: sidebarFrame.width, y: 0, width: contentFrame.width, height: contentFrame.height)
            }
            sidebarHorizontalConstraint?.isActive = false
            if right {
                sidebarHorizontalConstraint = sidebar.view.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor)
            } else {
                sidebarHorizontalConstraint = sidebar.view.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor)
            }
            sidebarHorizontalConstraint?.isActive = true
            split.adjustSubviews()
        }
        updateEdgeDividerConstraints(sidebarContainer: sidebarContainer)
        setSidebarVisible(SessionCoordinator.shared.settings.sidebarVisible, animated: false)
        sidebar.applyChromeColors()
        content.applyChrome()
    }

    private func setSidebarWidth(_ width: CGFloat, isAnimating: Bool = false) {
        let totalWidth = split.bounds.width
        guard totalWidth > 0, let panel = sidebarContainerView else {
            sidebarLog.debug("setSidebarWidth totalWidth=0 or no panel, deferring to next runloop turn (width=\(width))")
            DispatchQueue.main.async { [weak self] in self?.setSidebarWidth(width, isAnimating: isAnimating) }
            return
        }
        let sidebarOnRight = SessionCoordinator.shared.settings.sidebarOnRight
        let dividerThickness = split.dividerThickness
        let clampedWidth = max(0, min(width, totalWidth - dividerThickness))
        let contentWidth = totalWidth - clampedWidth - dividerThickness
        let height = split.bounds.height
        // `NSSplitView.setPosition` is documented as advisory and, in practice, can
        // silently clamp against a stale internally-cached arrangement that never
        // recomputed for the split view's current (live) bounds — verified 2026-09-06:
        // after a real window resize while the sidebar was collapsed, setPosition kept
        // leaving content pinned to the *pre-resize* width no matter what position was
        // requested, even though every geometry read (bounds/frame/window.frame) agreed
        // on the new size and the constrain delegate methods returned the correct,
        // unclamped values. `updateSidebarPlacement()` below already works around this
        // same unreliability by assigning subview frames directly — do the same here
        // instead of trusting setPosition.
        if sidebarOnRight {
            content.view.frame = NSRect(x: 0, y: 0, width: contentWidth, height: height)
            panel.frame = NSRect(x: contentWidth + dividerThickness, y: 0, width: clampedWidth, height: height)
        } else {
            panel.frame = NSRect(x: 0, y: 0, width: clampedWidth, height: height)
            content.view.frame = NSRect(x: clampedWidth + dividerThickness, y: 0, width: contentWidth, height: height)
        }
        if !isAnimating {
            split.needsDisplay = true
            sidebarLog.debug("setSidebarWidth width=\(width) totalWidth=\(totalWidth) sidebarOnRight=\(sidebarOnRight) -> panelWidth=\(clampedWidth) contentWidth=\(contentWidth)")
        }
    }

    /// Fired by `SplitChromeDelegate` on every split-view resize — animations, `viewDidLayout`,
    /// `setSidebarVisible`, and genuine user divider drags all funnel through this one
    /// notification with no reliable way to tell them apart by call site: `NSSplitView` doesn't
    /// guarantee the notification fires synchronously inside `setPosition`, so a "was I the one
    /// calling setPosition just now" boolean flag can already be back to `false` by the time
    /// this runs — misclassifying programmatic resizes (including every frame of the open/close
    /// slide animation) as user drags. `NSEvent.pressedMouseButtons` sidesteps the timing
    /// question entirely: it's only nonzero while a mouse button is physically held down, which
    /// is true during an actual divider drag and never true for a menu command, test, or
    /// animation-driven resize. Debounced — a drag fires this continuously, and writing to disk
    /// on every pixel would be wasteful.
    private func handlePotentialUserSidebarResize() {
        guard !SidebarSessionRowMenu.sessionFirstAtLaunch, NSEvent.pressedMouseButtons & 1 != 0,
              let panel = sidebarContainerView, !panel.isHidden
        else { return }
        updateContentLeadingInset()
        // Never persist below the delegate's own floor — if `allowFullCollapse` is ever
        // left stuck true (e.g. an interrupted collapse/expand animation) a real drag can
        // reach 0 here, which then bricks every future toggle (see
        // cmd-backslash-sidebar-zero-width: target computes to 0 in both directions).
        let width = max(Float(SplitChromeDelegate.sidebarMinWidth), Float(panel.frame.width))
        sidebarWidthConstraint?.constant = CGFloat(width)
        sidebarLog.debug("handlePotentialUserSidebarResize persisting width=\(width) (raw panel.frame.width=\(panel.frame.width))")
        sidebarWidthSaveWorkItem?.cancel()
        let workItem = DispatchWorkItem { [sidebarLog] in
            SessionCoordinator.shared.settings.sidebarWidth = width
            do {
                try SessionCoordinator.shared.settings.save()
            } catch {
                sidebarLog.debug("handlePotentialUserSidebarResize save failed: \(String(describing: error))")
            }
        }
        sidebarWidthSaveWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: workItem)
    }

    func toggleSidebarPosition() {
        SessionCoordinator.shared.settings.sidebarOnRight.toggle()
        sidebarVisibilitySaveWorkItem?.cancel()
        let workItem = DispatchWorkItem { [sidebarLog] in
            do {
                try SessionCoordinator.shared.settings.save()
            } catch {
                sidebarLog.debug("toggleSidebarPosition save failed: \(String(describing: error))")
            }
        }
        sidebarVisibilitySaveWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: workItem)
        updateSidebarPlacement()
    }

}

@MainActor
private final class DisplayLinkTarget: NSObject {
    private let action: (CADisplayLink) -> Void
    init(action: @escaping (CADisplayLink) -> Void) {
        self.action = action
    }
    @objc func fire(_ link: CADisplayLink) {
        action(link)
    }
}

@MainActor
private final class SplitChromeDelegate: NSObject, NSSplitViewDelegate {
    /// The floor a *user drag* can't shrink the sidebar below, on either side. Also the
    /// floor `MainSplitViewController` clamps a persisted `sidebarWidth` to before
    /// treating it as a toggle target — a width below this reaching disk is exactly how
    /// `cmd-backslash-sidebar-zero-width` bricked every future toggle.
    static var sidebarMinWidth: CGFloat {
        Bundle.main.bundleIdentifier == "com.vit129.kouen.preview" ? 265 : 200
    }
    static var sidebarMaxWidth: CGFloat {
        Bundle.main.bundleIdentifier == "com.vit129.kouen.preview" ? 380 : 320
    }
    /// The session-first sidebar only lists sessions, so its width is fixed and what the user resizes is
    /// the side panel. The other layout keeps the width the user dragged to.
    static var restingSidebarWidth: CGFloat {
        if SidebarSessionRowMenu.sessionFirstAtLaunch { return KouenDesign.sidebarWidth }
        return max(sidebarMinWidth, SessionCoordinator.shared.settings.sidebarWidth.map(CGFloat.init) ?? KouenDesign.sidebarWidth)
    }
    /// While a programmatic collapse/expand is running, let the divider reach 0 so the
    /// sidebar can fully disappear. At rest it's false, so a *user drag* still floors
    /// at `sidebarMinWidth` and can't shrink the sidebar to an unusable sliver.
    var allowFullCollapse = false
    /// The sidebar's own container view — lets the constrain floors below yield to a
    /// width of 0 whenever it's hidden, not just mid-animation (`allowFullCollapse`),
    /// and lets `shouldAdjustSizeOfSubview` opt it back into automatic resize while
    /// hidden so a real window resize (not just an explicit toggle) grows the content
    /// pane correctly. See `setSidebarWidth` for why the divider position itself is
    /// driven by direct frame assignment rather than these constrain values alone.
    weak var sidebarPanel: NSView?
    /// Fired on every resize (drag or programmatic) — the owner filters for genuine
    /// user drags via `NSEvent.pressedMouseButtons`.
    var onResize: (() -> Void)?

    func splitViewDidResizeSubviews(_ notification: Notification) {
        onResize?()
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimum: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        let right = SessionCoordinator.shared.settings.sidebarOnRight
        let hidden = sidebarPanel?.isHidden ?? false
        if right {
            guard index == 0 else { return proposedMinimum }
            let totalWidth = splitView.bounds.width
            return totalWidth - Self.sidebarMaxWidth
        } else {
            guard index == 0 else { return proposedMinimum }
            return (allowFullCollapse || hidden) ? 0 : Self.sidebarMinWidth
        }
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximum: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        let right = SessionCoordinator.shared.settings.sidebarOnRight
        let hidden = sidebarPanel?.isHidden ?? false
        if right {
            guard index == 0 else { return proposedMaximum }
            let totalWidth = splitView.bounds.width
            return (allowFullCollapse || hidden) ? totalWidth : (totalWidth - Self.sidebarMinWidth)
        } else {
            return index == 0 ? Self.sidebarMaxWidth : proposedMaximum
        }
    }

    func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        if SidebarSessionRowMenu.sessionFirstAtLaunch { return .zero }
        var rect = proposedEffectiveRect
        rect.size.width = 4
        return rect
    }

    // `setHoldingPriority` alone doesn't stick here — with a classic constrainMin/Max
    // delegate present, NSSplitView still redistributes width proportionally on window
    // resize. Explicitly opt the sidebar out of auto-resize so only the terminal side
    // absorbs window growth/shrink.
    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview subview: NSView) -> Bool {
        let right = SessionCoordinator.shared.settings.sidebarOnRight
        let sidebarIndex = right ? 1 : 0
        guard splitView.subviews.count > sidebarIndex, splitView.subviews[sidebarIndex] === subview else { return true }
        // Opting the sidebar out of auto-resize keeps it a fixed width while *visible*
        // (only the terminal absorbs window growth/shrink) — but while it's hidden/
        // collapsed, that same opt-out was blocking NSSplitView's own adjustSubviews()
        // from handing the resize delta to the content pane at all (a real window
        // resize/zoom while collapsed left content pinned at its pre-resize width,
        // even though sidebarPanel is already 0pt wide and opting it back in changes
        // nothing visually). Let it participate in redistribution while hidden so the
        // content pane actually grows/shrinks with the window.
        if sidebarPanel?.isHidden == true { return true }
        return false
    }
}
