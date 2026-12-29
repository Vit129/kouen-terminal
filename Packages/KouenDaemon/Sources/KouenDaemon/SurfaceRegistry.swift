#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import KouenCore
import KouenSettings

/// Single source of truth for Kouen session layout and notifications.
/// @unchecked Sendable: all access to `sessions` and `editor` is serialized by `lock`.
public final class SurfaceRegistry: @unchecked Sendable {
    private var sessions: [DaemonSurfaceID: RealPty] = [:]
    private var editor = SessionEditor()
    private let store = SessionStore()
    private let lock = NSLock()
    private var reviewFeedbackAttempts = ReviewFeedbackAttempts()
    private let workspaceOpenLock = NSLock()
    private let bufferStore = PasteBufferStore()
    private let taskStore = TaskStore()
    private let automationStore = AutomationStore()
    private let routingRuleStore = AgentRoutingRuleStore()
    private let savedLayoutStore = SavedLayoutStore()
    public let optionStore = OptionStore()
    public let environmentStore = EnvironmentStore()
    public let hookRegistry = HookRegistry()
    public typealias SessionIDResolver = @Sendable (AgentKind, Int32, String) -> String?
    public typealias OrphanReaper = @Sendable (AgentKind, Int32?, String?) -> Void
    public typealias ResumeWriter = @Sendable (String, String) -> Void
    public typealias SessionValidator = @Sendable (AgentKind, String, String, AgentSessionMode) -> AgentSessionExistence
    public typealias AgentScan = @Sendable () -> [String: AgentDetector.AgentDetection]

    private let sessionIDResolver: SessionIDResolver
    private let customOrphanReaper: OrphanReaper?
    private let asyncOrphanReaper: (@Sendable (AgentKind, Int32?, String?, Date?) -> Void)?
    private let customResumeWriter: ResumeWriter?
    private let shellReadinessTimeout: TimeInterval
    private let sessionValidator: SessionValidator
    private let agentScan: AgentScan
    /// Command line of a live process, by PID.
    private let agentArguments: @Sendable (Int32) -> [String]?
    /// Post-resume verification polls (seconds after the resume command is typed).
    private let resumeVerificationDelays: [TimeInterval]
    /// Set by `prepareForShutdown()`: PTY teardown during an orderly shutdown must not rewrite
    /// recovery metadata (a dying child is not the user exiting the agent). Guarded by `lock`.
    private var isShuttingDown = false
    /// Per-surface foreground command name updated by `refreshSurfaceMetadata()`, avoiding the
    /// tab-level `tab.currentCommand` overwrite bug where an idle split pane hides a busy one.
    private var surfaceCommands: [String: String] = [:]
    private let log: @Sendable (String) -> Void
    /// One-shot first-run / post-update banner, consumed by the first freshly created
    /// surface (see `injectVersionBannerIfPending`). nil when disabled (tests, embedded
    /// registries) or once shown for this build.
    private var pendingVersionBanner: PendingVersionBanner?
    private let versionBannerStore = VersionBannerStore()
    /// Set when the seen-build ack failed to reach disk (full disk, permissions): retried
    /// on later surface creations — without re-rendering the banner — so a transient write
    /// failure can't replay the one-shot card on the next daemon start.
    private var versionAckRetryNeeded = false
    /// tmux `show-messages`: recent rendered display-message lines (most recent last),
    /// capped so a chatty hook can't grow the daemon. Own lock (not `lock`): appends
    /// come from both the IPC handler (lock held) and hook firing (hookQueue, no lock).
    private var messageLog: [String] = []
    private let messageLogLock = NSLock()
    private static let messageLogCap = 50
    /// Opt-in lock/output instrumentation (off unless `KOUEN_DAEMON_METRICS=1`),
    /// surfaced via the `SIGUSR1` stats log. `DaemonServer` records output
    /// notifications and backlog through this same instance.
    public let metrics = DaemonMetrics()
    /// Hooks fire fire-and-forget here, never under `lock`, so a hook-bound command
    /// can re-enter `handle` (which locks) without deadlocking. Serial so hook
    /// reactions run in the order their events occurred.
    private let hookQueue = DispatchQueue(label: "com.vit129.kouen.hooks")
    private let precheckQueue = DispatchQueue(label: "com.vit129.kouen.automation-precheck", attributes: .concurrent)
    private let precheckGroup = DispatchGroup()
    private var hookExecutor: DaemonCommandExecutor?
    private let hookExecutionHelper: HookExecutor
    private struct ActiveAutomationRun {
        let surfaceID: String
        var promptDelivered: Bool = false
        var promptDeliveredAt: Date? = nil
        var sawAgent: Bool = false
    }
    /// Longer than `AgentScanner`'s 30 s idle scan interval so a slow-starting healthy agent
    /// never gets a second overlapping run before the scanner has had a chance to observe it.
    static let automationStartupGrace: TimeInterval = 45
    private let clock: @Sendable () -> Date
    private var inFlightAutomationIDs: Set<UUID> = []
    private var activeAutomationRuns: [UUID: ActiveAutomationRun] = [:]
    private let automationPromptDelay: TimeInterval
    private let computeDirtyTree: @Sendable (String) -> Bool
    /// Invoked after every layout commit with the new revision. `DaemonServer` uses
    /// this to push `snapshotChanged` to snapshot subscribers (the compositor).
    public var onSnapshotCommitted: ((Int) -> Void)?
    public var onTasksChanged: (() -> Void)?

    // MARK: Monitoring (Phase 5)
    /// Cheap per-surface output state, updated on the PTY read thread and drained by
    /// `processMonitors` on a timer. Kept off `lock` (its own tiny lock) so the hot output
    /// path never contends with layout mutations.
    struct SurfaceMonitor {
        var outputGeneration: UInt64 = 0
        var scannedGeneration: UInt64 = 0
        var sawOutput = false
        var sawPromptMark = false
        /// Exit status from the most recent `OSC 133;D;<code>` (command finished).
        var lastCommandExitCode: Int32?
        var promptMarkMatchCount = 0
        var sawBell = false
        var lastOutput = Date()
        /// OSC-aware bell-scan state, carried across PTY chunks (a sequence can split over reads).
        var bellScan: SurfaceRegistry.BellScanState = .normal
        var trailingOutput: Data = Data()

        mutating func claimPromptScan(now: Date) -> Bool {
            guard now.timeIntervalSince(lastOutput) >= 0.4, !trailingOutput.isEmpty,
                  outputGeneration != scannedGeneration else { return false }
            scannedGeneration = outputGeneration
            return true
        }
    }

    private static let promptMarkBytes: [UInt8] = [0x1B, 0x5D, 0x31, 0x33, 0x33, 0x3B, 0x41] // ESC ] 1 3 3 ; A

    /// Scan `data` for the OSC 133;A prompt mark (`ESC ] 1 3 3 ; A`), threading `matchedCount`
    /// across calls so sequences split across PTY chunks or surrounded by incomplete UTF-8
    /// sequences are still detected without allocating a `String`.
    static func scanForPromptMark(_ data: Data, matchedCount: inout Int) -> Bool {
        for byte in data {
            if byte == promptMarkBytes[matchedCount] {
                matchedCount += 1
                if matchedCount == promptMarkBytes.count {
                    matchedCount = 0
                    return true
                }
            } else if byte == promptMarkBytes[0] {
                matchedCount = 1
            } else {
                matchedCount = 0
            }
        }
        return false
    }

    /// Scan `data` for the last `ESC ] 133 ; D [; <code>]`.
    /// Returns `.some(code)` when an exit code is present, `.some(nil)` when `OSC 133;D` has no
    /// exit code, or `nil` when `data` contains no `OSC 133;D` sequence.
    static func scanForCommandExit(_ data: Data) -> Int32?? {
        let needle = Data([0x1B, 0x5D, 0x31, 0x33, 0x33, 0x3B, 0x44]) // ESC ] 133;D
        var result: Int32??
        var from = data.startIndex
        while let r = data.range(of: needle, in: from..<data.endIndex) {
            let i = r.upperBound
            if i < data.endIndex, data[i] == 0x3B { // ';'
                var digits = ""
                var j = i + 1
                while j < data.endIndex, data[j] >= 0x30, data[j] <= 0x39, digits.count < 4 {
                    digits.append(Character(UnicodeScalar(data[j]))); j += 1
                }
                result = .some(Int32(digits))
            } else if i < data.endIndex, data[i] == 0x07 || data[i] == 0x1B { // BEL or ST
                result = .some(nil)
            }
            from = r.upperBound
        }
        return result
    }

    /// State for the lightweight bell scan in `noteSurfaceOutput`. A BEL (0x07) is a real terminal
    /// bell only in `normal`; a BEL terminating or inside a string sequence (OSC/DCS/APC/PM/SOS) is
    /// not — most importantly the OSC 133 prompt marks shell integration emits on every prompt.
    enum BellScanState: Equatable { case normal, esc, string, stringEsc }

    /// Scan `data` for real control-BELs, threading `state` across calls so a sequence split across
    /// chunks is handled. Returns true if a genuine bell (not a string-sequence terminator) was
    /// seen. Static + pure so it is unit-testable.
    static func scanForBell(_ data: Data, state: inout BellScanState) -> Bool {
        var sawBell = false
        for byte in data {
            switch state {
            case .normal:
                if byte == 0x1B { state = .esc }
                else if byte == 0x07 { sawBell = true }
            case .esc:
                switch byte {
                case 0x5D, 0x50, 0x5F, 0x5E, 0x58: state = .string   // OSC ] / DCS P / APC _ / PM ^ / SOS X
                case 0x1B: state = .esc                              // ESC restarts escape parsing
                case 0x07: sawBell = true; state = .normal           // BEL after a non-string ESC: real
                default: state = .normal                             // CSI, ST, other escapes
                }
            case .string:
                // A BEL terminates an OSC (xterm) and is data inside the others — never a bell.
                // CAN/SUB abort a string sequence (as the VT parser does), so an unterminated string
                // can't pin the scanner and swallow every later bell.
                if byte == 0x07 { state = .normal }
                else if byte == 0x18 || byte == 0x1A { state = .normal } // CAN / SUB abort
                else if byte == 0x1B { state = .stringEsc }
            case .stringEsc:
                if byte == 0x5C { state = .normal }                  // ST (ESC \) terminates the string
                else if byte == 0x1B { state = .stringEsc }          // another ESC; keep waiting
                else { state = .string }                             // ESC was data; stay in the string
            }
        }
        return sawBell
    }
    private var monitors: [String: SurfaceMonitor] = [:]
    private let monitorLock = NSLock()
    private var monitorTimer: DispatchSourceTimer?

    /// Per-cwd cache backing the Dirty Tree half of the write-origin guard (P46 Phase 3 follow-up)
    /// — `monitorLock`-guarded alongside the other small per-surface caches.
    private var dirtyTreeCache: [String: (dirty: Bool, checkedAt: Date)] = [:]
    private var dirtyCheckInProgress: Set<String> = []

    /// Full Tier 1 verification failure output per surface (P46 Phase 4 follow-up) —
    /// `monitorLock`-guarded alongside the other small per-surface caches. `tab.notificationText`
    /// only holds a one-line summary; this is the full text `.getVerificationOutput` serves to
    /// `@builderror` and the "Feed to Agent" notification action.
    private var lastVerificationOutput: [String: String] = [:]

    /// Last time a `.human`-origin write landed on each surface — `monitorLock`-guarded
    /// alongside `monitors`, same lock discipline, no new lock object. P46 Pillar 6 gap 3:
    /// arbitrates a human keystroke against a concurrent automation `send`/`sendKeys` on the
    /// same surface, so they can't interleave into one broken command.
    private var lastHumanWriteAt: [String: Date] = [:]

    private func pruneSurfaceStateLocked(surfaceID: String) {
        monitors.removeValue(forKey: surfaceID)
        lastVerificationOutput.removeValue(forKey: surfaceID)
        lastHumanWriteAt.removeValue(forKey: surfaceID)
    }

    private func pruneStaleDirtyTreeCacheLocked() {
        let now = Date()
        for (cwd, cached) in dirtyTreeCache {
            if now.timeIntervalSince(cached.checkedAt) > 60 {
                dirtyTreeCache.removeValue(forKey: cwd)
            }
        }
    }

    /// How long an automation write is rejected after the surface's last human keystroke —
    /// long enough to cover natural gaps mid-burst of typing, short enough that automation
    /// isn't locked out for long once the human actually stops.
    private static let humanWriteLockWindow: TimeInterval = 1.5

    private let persistedDefaultShell: String?

    public convenience init(
        enableVersionBanner: Bool = false,
        sessionValidator: SessionValidator? = nil,
        sessionIDResolver: @escaping SessionIDResolver = SurfaceRegistry.defaultSessionIDResolver,
        orphanReaper: OrphanReaper? = nil,
        resumeWriter: ResumeWriter? = nil,
        shellReadinessTimeout: TimeInterval = 8.0,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.init(
            enableVersionBanner: enableVersionBanner,
            sessionValidator: sessionValidator,
            sessionIDResolver: sessionIDResolver,
            orphanReaper: orphanReaper,
            asyncOrphanReaper: nil,
            resumeWriter: resumeWriter,
            shellReadinessTimeout: shellReadinessTimeout,
            agentScan: nil,
            resumeVerificationDelays: [2, 5, 12],
            log: log
        )
    }

    init(
        enableVersionBanner: Bool = false,
        sessionValidator: SessionValidator? = nil,
        sessionIDResolver: @escaping SessionIDResolver = SurfaceRegistry.defaultSessionIDResolver,
        orphanReaper: OrphanReaper? = nil,
        asyncOrphanReaper: (@Sendable (AgentKind, Int32?, String?, Date?) -> Void)? = nil,
        resumeWriter: ResumeWriter? = nil,
        shellReadinessTimeout: TimeInterval = 8.0,
        agentScan: AgentScan? = nil,
        agentArguments: @escaping @Sendable (Int32) -> [String]? = AgentDetector.processArguments,
        resumeVerificationDelays: [TimeInterval] = [2, 5, 12],
        automationPromptDelay: TimeInterval = 3.0,
        clock: @escaping @Sendable () -> Date = { Date() },
        computeDirtyTree: (@Sendable (String) -> Bool)? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.automationPromptDelay = automationPromptDelay
        self.clock = clock
        self.computeDirtyTree = computeDirtyTree ?? { WorktreeManager().isDirty(worktreePath: $0) }
        self.sessionValidator = sessionValidator ?? { kind, sid, cwd, mode in
            AgentSessionValidator.existence(kind: kind, sessionID: sid, cwd: cwd, mode: mode)
        }
        self.agentScan = agentScan ?? { AgentDetector.scan(table: AgentTable.loadFromDisk()) }
        self.agentArguments = agentArguments
        self.resumeVerificationDelays = resumeVerificationDelays
        self.sessionIDResolver = sessionIDResolver
        self.customOrphanReaper = orphanReaper
        self.asyncOrphanReaper = asyncOrphanReaper
        self.customResumeWriter = resumeWriter
        self.shellReadinessTimeout = shellReadinessTimeout
        self.log = log
        self.hookExecutionHelper = HookExecutor(hookRegistry: hookRegistry, hookQueue: hookQueue)
        let defaultShell = KouenSettings.load().defaultShell
        let trimmedDefaultShell = defaultShell.trimmingCharacters(in: .whitespacesAndNewlines)
        persistedDefaultShell = trimmedDefaultShell.isEmpty ? nil : defaultShell
        // Captured before `store.load()` materializes anything: "no layout.json" is what
        // distinguishes a true first install (welcome banner) from an update (what's-new).
        let hadExistingLayout = FileManager.default.fileExists(atPath: KouenPaths.snapshotURL.path)
        if enableVersionBanner {
            let lastSeen = versionBannerStore.loadLastSeenBuild()
            pendingVersionBanner = VersionBannerStore.decidePending(
                lastSeenBuild: lastSeen,
                currentBuild: KouenVersion.build,
                hadExistingLayout: hadExistingLayout
            )
            // A downgrade shows nothing, but records the lower build so the eventual
            // re-upgrade banners again.
            if pendingVersionBanner == nil, let lastSeen, lastSeen != KouenVersion.build {
                versionBannerStore.markSeen()
            }
        }
        editor.snapshot = store.load()
        if editor.snapshot.workspaces.isEmpty {
            editor.snapshot = SessionSnapshot()
            try? store.saveImmediately(editor.snapshot)
        }
        ensureAllSnapshotSurfaces()
        // A first install has no layout to restore — the seeded default tab IS the first
        // surface the user ever sees, so the welcome banner lands there instead of waiting
        // for an explicit new-tab. Updates keep restored panes untouched (banner waits for
        // the first user-created surface).
        if !hadExistingLayout, pendingVersionBanner != nil,
           let firstID = editor.snapshot.workspaces.first?.sessions.first?.tabs.first?
               .rootPane.allSurfaceIDs().first,
           let firstSession = sessions[firstID.uuidString] {
            injectVersionBannerIfPending(into: firstSession, columns: 80)
        }
        cleanupOrphanScrollbackFiles()
        let sweepTargets = collectStartupSweepTargetsLocked()
        if !sweepTargets.repoPaths.isEmpty {
            DispatchQueue.global(qos: .utility).async {
                Self.sweepStrayAgentWorktrees(
                    repoPaths: sweepTargets.repoPaths,
                    activeWorktreePaths: sweepTargets.activeWorktreePaths
                )
            }
        }
        // Wire hook execution: bound commands run server-side via the registry's own
        // handlers. `fire` invokes this on `hookQueue` (off-lock), so re-entering
        // `handle` here is safe.
        let executor = DaemonCommandExecutor(registry: self)
        hookExecutor = executor
        hookRegistry.setExecutor { command, context in
            executor.execute(command, context: context)
        }
        startMonitorTimer()
    }

    // MARK: - Output monitoring (activity / silence / bell)

    private func startMonitorTimer() {
        let timer = DispatchSource.makeTimerSource(queue: hookQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.processMonitors() }
        timer.resume()
        monitorTimer = timer
    }

    /// Stop the periodic activity/silence/bell monitor timer (orderly daemon shutdown / tests).
    public func stopMonitoring() {
        monitorTimer?.cancel()
        monitorTimer = nil
    }

    /// Marks shutdown and waits briefly for any in-flight `precheckQueue` automation jobs to finish
    /// or bail before registry teardown.
    public func stopPrechecks(timeout: DispatchTimeInterval = .seconds(2)) {
        lock.lock()
        isShuttingDown = true
        lock.unlock()
        _ = precheckGroup.wait(timeout: .now() + timeout)
    }

    /// Record output for a surface — runs on the PTY read thread, so it must stay cheap
    /// (no `lock`, no snapshot walk): just flag output / bell, stamp the time, and append to trailing buffer.
    /// `internal` (not `private`) so tests can drive the prompt-detection path directly instead of
    /// spinning a real PTY — same reasoning as `processMonitors` below.
    func noteSurfaceOutput(surfaceKey: String, data: Data) {
        monitorLock.lock()
        monitors[surfaceKey, default: SurfaceMonitor()].sawOutput = true
        monitors[surfaceKey, default: SurfaceMonitor()].outputGeneration &+= 1
        monitors[surfaceKey, default: SurfaceMonitor()].lastOutput = Date()
        if !monitors[surfaceKey, default: SurfaceMonitor()].sawPromptMark,
           Self.scanForPromptMark(
               data,
               matchedCount: &monitors[surfaceKey, default: SurfaceMonitor()].promptMarkMatchCount
           ) {
            monitors[surfaceKey, default: SurfaceMonitor()].sawPromptMark = true
        }
        if let code = Self.scanForCommandExit(data) {
            monitors[surfaceKey, default: SurfaceMonitor()].lastCommandExitCode = code
        }
        // Parser-aware bell: a raw `data.contains(0x07)` mistakes the OSC-terminator BEL that shell
        // integration emits on every prompt (OSC 133) for a real terminal bell. The scan threads
        // its state through `m.bellScan` so a sequence spanning chunks is still handled correctly.
        if Self.scanForBell(data, state: &monitors[surfaceKey, default: SurfaceMonitor()].bellScan) {
            monitors[surfaceKey, default: SurfaceMonitor()].sawBell = true
        }
        // P46 Pillar 6 gap 1: 1024 bytes was too small to reliably keep a full prompt signature
        // (e.g. a boxed "Allow tool?" prompt with surrounding ANSI framing) in the tail once
        // a wrapped CLI prints padding/borders around it — widened to 4096.
        monitors[surfaceKey, default: SurfaceMonitor()].trailingOutput.append(data)
        let tailCount = monitors[surfaceKey, default: SurfaceMonitor()].trailingOutput.count
        if tailCount > 4096 {
            monitors[surfaceKey, default: SurfaceMonitor()].trailingOutput.removeFirst(tailCount - 4096)
        }
        monitorLock.unlock()
    }

    /// Time elapsed since the surface last produced output, or nil if no monitor exists.
    /// `internal` so tests can poll for background PTY output to settle without fixed sleeps.
    func surfaceIdleTime(for surfaceKey: String) -> TimeInterval? {
        monitorLock.lock()
        defer { monitorLock.unlock() }
        guard let m = monitors[surfaceKey] else { return nil }
        return Date().timeIntervalSince(m.lastOutput)
    }

    /// Clear a surface's trailing output buffer under `monitorLock`.
    /// `internal` so tests driving prompt-detection can start from a clean slate.
    func resetTrailingOutput(surfaceKey: String) {
        resetTrailingOutputLocked(surfaceKey: surfaceKey)
    }

    /// Drain the monitor state (timer) and raise activity/silence/bell alerts on non-current
    /// windows, gated on the matching option. Sets the tab flag (surfaced as `#`/`~`/`!` in
    /// `#{window_flags}`) and fires the hook — both only on a real transition.
    /// Also scans trailing output for interactive prompt signatures to transition waiting agent tabs.
    /// `internal` (not `private`) so `SurfaceRegistryTests` can invoke a tick directly instead of
    /// waiting on the real 0.5s `DispatchSourceTimer`.
    func processMonitors() {
        monitorLock.lock()
        let now = Date()
        var drained: [String: (sawOutput: Bool, sawBell: Bool, idle: TimeInterval, generation: UInt64, scan: Bool, trailing: Data)] = [:]
        for (key, var m) in monitors {
            let scan = m.claimPromptScan(now: now)
            drained[key] = (m.sawOutput, m.sawBell, now.timeIntervalSince(m.lastOutput), m.outputGeneration, scan, m.trailingOutput)
            m.sawOutput = false
            m.sawBell = false
            monitors[key] = m
        }
        monitorLock.unlock()
        guard !drained.isEmpty else { return }

        // Prompt decoding and regular expressions do not need the registry lock.
        let prompts = drained.mapValues { state -> AgentAttentionDetector.AttentionPrompt? in
            guard state.scan, let text = String(data: state.trailing, encoding: .utf8) else { return nil }
            return AgentAttentionDetector.detectPrompt(in: text)
        }

        lock.lock()
        defer { lock.unlock() }
        let wantActivity = optionStore.get("monitor-activity")?.boolValue ?? false
        let wantBell = optionStore.get("monitor-bell")?.boolValue ?? true
        let silenceSeconds = optionStore.get("monitor-silence")?.intValue ?? 0
        // The orphan sweep runs even when every monitor option is off, so dead-surface keys never
        // accumulate; only the alert processing below is gated on the options being enabled.
        let monitoring = wantActivity || wantBell || silenceSeconds > 0
        var changed = false
        var fired: [(HookEvent, String)] = []
        var orphans: [String] = []
        for (key, st) in drained {
            guard let match = editor.tab(forSurfaceKey: key) else {
                // Output for a surface with no tab — an in-flight PTY read raced `closeSurfaces`
                // and re-created the monitor entry after teardown. Evict it so `monitors` can't
                // grow unbounded with dead-surface keys that nothing will ever clean.
                orphans.append(key)
                continue
            }

            // Phase 5 Agent Attention Detection: if output has been quiet for >= 0.4s and trailing output matches a prompt
            let tab = editor.snapshot.workspaces
                .first(where: { $0.id == match.workspaceID })?
                .sessions.flatMap(\.tabs)
                .first(where: { $0.id == match.tabID })
            monitorLock.lock()
            let generationMatches = monitors[key]?.outputGeneration == st.generation
            let prompt = generationMatches ? (prompts[key] ?? nil) : nil
            if prompt != nil, tab?.status != .waiting {
                monitors[key]?.trailingOutput = Data()
            }
            monitorLock.unlock()
            if let prompt {
                if tab?.status != .waiting {
                    markWaiting(surfaceKey: key, text: prompt.summary)
                    changed = true
                    let notif = AgentNotification(
                        surfaceID: UUID(uuidString: key),
                        daemonSurfaceID: key,
                        title: "Agent Waiting",
                        body: prompt.summary
                    )
                    NotificationBus.shared.post(notif)
                    fired.append((.notificationPosted, key))
                }
            } else if generationMatches, tab?.status == .waiting, st.sawOutput {
                // P46 Pillar 6 gap 1: the agent produced fresh output since the last tick and no
                // prompt signature remains at the tail — it moved on by itself (no explicit "done"
                // signal, e.g. no OSC 9;4) rather than the user answering it. Without this, a tab
                // once marked `.waiting` stayed stuck for the rest of the turn.
                if clearWaitingStatusLocked(surfaceKey: key) { changed = true }
            }

            guard monitoring,
                  !editor.tabIsCurrent(workspaceID: match.workspaceID, tabID: match.tabID) else { continue }
            if wantActivity, st.sawOutput,
               editor.setTabAlerts(workspaceID: match.workspaceID, tabID: match.tabID, activity: true) {
                changed = true; fired.append((.paneActivity, key))
            }
            if wantBell, st.sawBell,
               editor.setTabAlerts(workspaceID: match.workspaceID, tabID: match.tabID, bell: true) {
                changed = true; fired.append((.paneBell, key))
            }
            if silenceSeconds > 0, !st.sawOutput, st.idle >= Double(silenceSeconds),
               editor.setTabAlerts(workspaceID: match.workspaceID, tabID: match.tabID, silence: true) {
                changed = true; fired.append((.paneSilence, key))
            }
        }
        if changed { commit(immediate: false) }
        for (event, key) in fired { fireHookLocked(event, surfaceKey: key) }
        if !orphans.isEmpty {
            monitorLock.lock()
            for key in orphans { pruneSurfaceStateLocked(surfaceID: key) }
            pruneStaleDirtyTreeCacheLocked()
            monitorLock.unlock()
        }
    }

    public var snapshot: SessionSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return editor.snapshot
    }

    /// The current layout revision without copying the whole `SessionSnapshot`
    /// (which the `snapshot` getter does, retaining every workspace/tab/pane array).
    /// Used by `daemon-stats` so reading one `Int` doesn't deep-copy under the lock.
    public var revision: Int {
        lock.lock()
        defer { lock.unlock() }
        return editor.snapshot.revision
    }

    /// Aggregate counts for `daemon-stats`. The registry lock is held only long
    /// enough to copy the session references; each `scrollbackByteCount` (which
    /// takes that PTY's own `scrollbackLock`) is then summed **off** the registry
    /// lock, so a stats read no longer blocks layout mutations while it walks
    /// every surface. The `Array` holds **strong references**, so a surface closed
    /// concurrently can't be deallocated mid-sum (its `scrollbackByteCount` stays a
    /// valid guarded read); the totals are mutually consistent with the copied set.
    public var surfaceTelemetry: (surfaceCount: Int, scrollbackBytes: Int) {
        acquireRegistryLock()
        let surfaces = Array(sessions.values)
        lock.unlock()
        let bytes = surfaces.reduce(0) { $0 + $1.scrollbackByteCount }
        return (surfaces.count, bytes)
    }

    /// Acquire the registry lock, timing the wait when metrics are enabled. The
    /// disabled path is a single branch then a plain `lock.lock()`. Paired with a
    /// normal `lock.unlock()` (or `defer`) at the call site. Used at the two
    /// dominant lock holders — `handle` and `surfaceTelemetry`; other `lock.lock()`
    /// sites are left uninstrumented.
    private func acquireRegistryLock() {
        guard metrics.enabled else { lock.lock(); return }
        let start = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        metrics.recordLockWait(nanos: DispatchTime.now().uptimeNanoseconds &- start)
    }

    /// A worktree whose session just closed: removed (after the project's archive script) only if clean.
    struct WorktreeCleanup: Sendable {
        let path: String
        let parent: String?
    }

    /// Everything `.closeSession` does under the registry lock; no git, no scripts. The caller owns the
    /// returned worktree cleanups and must run them with `cleanupWorktree` once the lock is released.
    private func closeSessionLocked(_ sessionID: UUID) -> (IPCResponse, [WorktreeCleanup]) {
        let closingSession = editor.snapshot.workspaces
            .flatMap(\.sessions)
            .first(where: { $0.id == sessionID })
        let closedSurfaces = closingSession?
            .tabs
            .flatMap { $0.rootPane.allSurfaceIDs().map(\.uuidString) } ?? []
        let candidateWorktrees: [WorktreeCleanup] = closingSession?.tabs.compactMap {
            guard let wt = $0.worktreePath else { return nil }
            return WorktreeCleanup(path: wt, parent: $0.parentRepoPath)
        } ?? []
        // Hook context captured BEFORE the close: `#{session_name}` must describe
        // the session that closed, not whatever survives it.
        let closedContext = buildFormatContext(
            surfaceKey: (closingSession?.activeTab ?? closingSession?.tabs.first)?
                .rootPane.allSurfaceIDs().first?.uuidString
        )
        guard editor.closeSession(sessionID) else { return (.error("Session not found"), []) }
        closeSurfaces(closedSurfaces)
        // Drop the session's per-session env so entries don't accumulate in environment.json.
        environmentStore.clearSession(sessionID.uuidString)
        ensureAllSnapshotSurfaces()
        let cleanups = filterUnreferencedWorktreesLocked(candidateWorktrees)
        commit()
        fireHookLocked(.sessionClosed, context: closedContext)
        return (.ok, cleanups)
    }

    /// Everything `.closeTab` does under the registry lock; no git, no scripts. The caller owns the
    /// returned worktree cleanups and must run them with `cleanupWorktree` once the lock is released.
    private func closeTabLocked(_ tabID: UUID) -> (IPCResponse, [WorktreeCleanup]) {
        let owningSession = editor.snapshot.workspaces
            .flatMap(\.sessions)
            .first(where: { $0.tabs.contains { $0.id == tabID } })?.id
        // Grouped sessions: killing a window removes it from every member (tmux).
        // Counterparts + their surfaces gathered BEFORE the close mutates the snapshot.
        let counterparts = editor.groupCounterparts(of: tabID)
        let allTabs = editor.snapshot.workspaces.flatMap { $0.sessions.flatMap { $0.tabs } }
        let closingTabs = ([tabID] + counterparts).compactMap { id in
            allTabs.first(where: { $0.id == id })
        }
        // Union the surfaces of the window AND its counterparts: a peer's local split can
        // diverge the layout, so a counterpart may carry surfaces this copy doesn't — omit
        // them and those PTYs leak when the peer tab closes (closeSurfaces only reaps the
        // ids it's handed, and nothing else sweeps surfaces orphaned mid-run).
        let closedSurfaces = Array(Set(closingTabs.flatMap {
            $0.rootPane.allSurfaceIDs().map(\.uuidString)
        }))
        let candidateWorktrees: [WorktreeCleanup] = closingTabs.compactMap {
            guard let wt = $0.worktreePath else { return nil }
            return WorktreeCleanup(path: wt, parent: $0.parentRepoPath)
        }
        guard editor.closeTab(tabID) else { return (.error("Tab not found"), []) }
        for counterpart in counterparts { _ = editor.closeTab(counterpart) }
        closeSurfaces(closedSurfaces)
        ensureAllSnapshotSurfaces()
        // tmux `renumber-windows`: keep indices contiguous after a tab closes.
        if optionStore.get("renumber-windows")?.boolValue == true, let owningSession {
            _ = editor.renumberWindows(sessionID: owningSession)
        }
        let cleanups = filterUnreferencedWorktreesLocked(candidateWorktrees)
        commit()
        fireHookLocked(.afterKillTab)
        return (.ok, cleanups)
    }

    /// Deduplicates `candidates` by normalized path and drops any path still referenced by a remaining open tab.
    private func filterUnreferencedWorktreesLocked(_ candidates: [WorktreeCleanup]) -> [WorktreeCleanup] {
        guard !candidates.isEmpty else { return [] }
        let activePaths = Set(
            editor.snapshot.workspaces
                .flatMap(\.sessions)
                .flatMap(\.tabs)
                .compactMap(\.worktreePath)
                .map(Self.normalizedPath)
        )
        var seen = Set<String>()
        var result: [WorktreeCleanup] = []
        for candidate in candidates {
            let norm = Self.normalizedPath(candidate.path)
            guard !activePaths.contains(norm), seen.insert(norm).inserted else { continue }
            result.append(candidate)
        }
        return result
    }

    private static func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func collectStartupSweepTargetsLocked() -> (repoPaths: Set<String>, activeWorktreePaths: Set<String>) {
        let tabs = editor.snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs)
        var activeWorktreePaths = Set<String>()
        var repoPaths = Set<String>()
        for tab in tabs {
            if let wt = tab.worktreePath {
                activeWorktreePaths.insert(Self.normalizedPath(wt))
            }
            if let parent = tab.parentRepoPath, !parent.isEmpty {
                repoPaths.insert(Self.normalizedPath(parent))
            } else if tab.worktreePath == nil, let root = WorktreeManager.fastRepoRoot(for: tab.cwd) {
                repoPaths.insert(Self.normalizedPath(root))
            }
        }
        return (repoPaths, activeWorktreePaths)
    }

    private func currentOutputGeneration(surfaceKey: String) -> UInt64 {
        monitorLock.lock()
        defer { monitorLock.unlock() }
        return monitors[surfaceKey]?.outputGeneration ?? 0
    }

    private func isAutomationPaneReady(
        surfaceKey: String,
        baselineGeneration: UInt64,
        idleInterval: TimeInterval
    ) -> Bool {
        monitorLock.lock()
        defer { monitorLock.unlock() }
        guard let m = monitors[surfaceKey], m.outputGeneration > baselineGeneration else { return false }
        return Date().timeIntervalSince(m.lastOutput) >= idleInterval
    }

    /// Polls `surfaceID` until new output arrives and settles idle for `idleWindow` before typing
    /// `prompt`. Falls back to sending anyway once `automationPromptDelay` elapses and logs it.
    private func scheduleAutomationPromptWrite(
        surfaceID: String,
        automationID: UUID,
        prompt: String,
        baselineGeneration: UInt64,
        idleWindow: TimeInterval = 0.6,
        pollInterval: TimeInterval = 0.05
    ) {
        let timeout = max(automationPromptDelay, 0.01)
        let deadline = Date().addingTimeInterval(timeout)

        @Sendable func step() {
            hookQueue.asyncAfter(deadline: .now() + pollInterval) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let alive = !self.isShuttingDown && self.sessions[surfaceID] != nil
                self.lock.unlock()
                guard alive else { return }

                if self.isAutomationPaneReady(
                    surfaceKey: surfaceID,
                    baselineGeneration: baselineGeneration,
                    idleInterval: idleWindow
                ) {
                    let response = self.handle(.send(surfaceID: surfaceID, text: prompt + "\n", origin: .automation))
                    self.recordAutomationPromptResult(automationID: automationID, surfaceID: surfaceID, response: response)
                    return
                }

                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    let msg = "KouenDaemon: automation \(automationID) readiness wait timed out after \(String(format: "%.2f", timeout))s for surface \(surfaceID); sending prompt anyway"
                    self.log(msg)
                    fputs(msg + "\n", kouenStderr)
                    let response = self.handle(.send(surfaceID: surfaceID, text: prompt + "\n", origin: .automation))
                    self.recordAutomationPromptResult(automationID: automationID, surfaceID: surfaceID, response: response)
                    return
                }

                step()
            }
        }

        step()
    }

    /// Sweeps clean, unreferenced `.kouen-worktrees/agent-*`, `auto-*`, and `auto/*` worktrees for
    /// repos known from the restored snapshot. Never touches dirty worktrees or other worktrees.
    static func sweepStrayAgentWorktrees(repoPaths: Set<String>, activeWorktreePaths: Set<String>) {
        let mgr = WorktreeManager()
        for repoPath in repoPaths {
            let strays = mgr.findStrayAgentWorktrees(in: repoPath, activeWorktreePaths: activeWorktreePaths)
            for stray in strays {
                guard !mgr.isDirty(worktreePath: stray.path) else { continue }
                cleanupWorktree(WorktreeCleanup(path: stray.path, parent: repoPath))
            }
        }
    }

    private static func deleteAutoBranchIfSafe(repoPath: String, branch: String) {
        guard branch.hasPrefix("auto/") else { return }
        _ = ProcessRunner.run(executable: "/usr/bin/git", arguments: ["branch", "-d", branch], in: repoPath, timeout: 10)
    }

    private static func notifyUntrustedScript(kind: String, repoPath: String, registry: SurfaceRegistry?) {
        let canonical = ProjectTrustStore.canonicalRepoPath(repoPath)
        let message = "Skipped untrusted \(kind) in \(canonical). Approve with: kouen-cli project trust \"\(canonical)\""
        fputs("KouenDaemon: \(message)\n", kouenStderr)
        if let registry {
            registry.log(message)
            registry.postDisplayMessage(message)
        } else {
            NotificationBus.shared.post(AgentNotification(
                surfaceID: nil,
                daemonSurfaceID: nil,
                title: "Kouen",
                body: message
            ))
        }
    }

    private static func launchSetupScriptIfTrusted(
        parentRepoPath: String,
        worktreePath: String,
        registry: SurfaceRegistry?
    ) {
        if ProjectTrustStore.shared.needsApproval(repoPath: parentRepoPath) {
            notifyUntrustedScript(kind: "setupScript", repoPath: parentRepoPath, registry: registry)
            return
        }
        ProjectConfig.launchSetupScript(parentRepoPath: parentRepoPath, worktreePath: worktreePath, isTrusted: true)
    }

    /// Clean up the worktree if it's not dirty. Slow (git, archive script up to 30 s): never call it
    /// while holding `lock` from the daemon's serial queue.
    private static func cleanupWorktree(_ wt: WorktreeCleanup, registry: SurfaceRegistry? = nil) {
        let mgr = WorktreeManager()
        let repoPath = wt.parent ?? mgr.repoRoot(for: wt.path) ?? wt.path
        guard !mgr.isDirty(worktreePath: wt.path) else { return }
        let branch = mgr.currentBranch(at: wt.path)
        // P32 F3: run the project's archiveScript (if any) before the worktree dir disappears —
        // the only point where the worktree still exists but the task is definitely ending.
        if let config = ProjectConfig.load(from: wt.path),
           let archive = config.archiveScript, !archive.isEmpty {
            if ProjectTrustStore.shared.needsApproval(repoPath: repoPath, configDirectory: wt.path) {
                notifyUntrustedScript(kind: "archiveScript", repoPath: repoPath, registry: registry)
            } else {
                mgr.runArchiveScript(archive, cwd: wt.path, env: config.env)
            }
        }
        if mgr.remove(repoPath: repoPath, worktreePath: wt.path),
           let branch, branch != "HEAD" {
            if branch.hasPrefix("agent/") {
                _ = mgr.deleteBranchIfSafe(repoPath: repoPath, branch: branch)
            } else if branch.hasPrefix("auto/") {
                deleteAutoBranchIfSafe(repoPath: repoPath, branch: branch)
            }
        }
    }

    /// Worktree requests touch only `WorktreeManager`/`ProjectConfig`, never registry state.
    private static func worktreeResponse(for request: IPCRequest, registry: SurfaceRegistry? = nil) -> IPCResponse? {
        switch request {
        case let .worktreeList(repoPath):
            return .worktrees(WorktreeManager().list(repoPath: repoPath).map(Self.worktreeInfoSummary))
        case let .worktreeCreate(repoPath, sessionID, branch, baseRef):
            guard let path = WorktreeManager().create(
                repoPath: repoPath, sessionID: sessionID, branch: branch, baseRef: baseRef
            ) else {
                return .error("git worktree add failed")
            }
            // Each worktree needs its own deps (never a symlinked node_modules — CASE-041), so
            // the project's setupScript runs here, detached, same as the in-app task path.
            launchSetupScriptIfTrusted(parentRepoPath: repoPath, worktreePath: path, registry: registry)
            return .worktreePath(path)
        case let .worktreeRemove(repoPath, worktreePath, force):
            let ok = WorktreeManager().remove(repoPath: repoPath, worktreePath: worktreePath, force: force)
            return ok ? .ok : .error("git worktree remove failed")
        default:
            return nil
        }
    }

    /// Requests whose work is git or a script (slow, up to ~30 s). They must not run under `lock` nor on
    /// `DaemonServer`'s serial queue, or every other client waits behind one slow call. Returns `false`
    /// when `request` is not one of them (use `handle`); otherwise takes ownership and calls `completion`
    /// from a background queue.
    public func handleOffLock(_ request: IPCRequest, completion: @escaping @Sendable (IPCResponse) -> Void) -> Bool {
        let queue = DispatchQueue.global(qos: .userInitiated)
        switch request {
        case let .sendReviewFeedback(feedback):
            queue.async { completion(self.sendReviewFeedback(feedback)) }
            return true
        case let .closeTab(tabID):
            acquireRegistryLock()
            let (response, cleanups) = closeTabLocked(tabID)
            lock.unlock()
            guard !cleanups.isEmpty else { completion(response); return true }
            queue.async { [weak self] in
                for cleanup in cleanups { Self.cleanupWorktree(cleanup, registry: self) }
                completion(response)
            }
            return true
        case let .closeSession(sessionID):
            acquireRegistryLock()
            let (response, cleanups) = closeSessionLocked(sessionID)
            lock.unlock()
            guard !cleanups.isEmpty else { completion(response); return true }
            queue.async { [weak self] in
                for cleanup in cleanups { Self.cleanupWorktree(cleanup, registry: self) }
                completion(response)
            }
            return true
        case let .workspaceOpen(projectPath, branch, create):
            queue.async { [weak self] in
                completion(self?.openWorkspaceProject(projectPath, branch: branch, create: create) ?? .error("Daemon unavailable"))
            }
            return true
        case .worktreeList, .worktreeCreate, .worktreeRemove:
            queue.async { [weak self] in
                completion(Self.worktreeResponse(for: request, registry: self) ?? .error("unsupported request"))
            }
            return true
        case let .automationRunNow(id):
            guard let a = automationStore.get(id: id), a.effectiveWorkspaceMode == "worktree" else {
                return false
            }
            acquireRegistryLock()
            if isShuttingDown {
                lock.unlock()
                completion(.error("Daemon shutting down"))
                return true
            }
            if isAutomationActiveLocked(id, now: clock()) {
                lock.unlock()
                automationStore.recordRun(id: id, status: "skipped: previous run active")
                completion(.error("Automation already running"))
                return true
            }
            inFlightAutomationIDs.insert(id)
            lock.unlock()
            queue.async { [weak self] in
                guard let self else {
                    completion(.error("Daemon unavailable"))
                    return
                }
                guard let prepared = Self.prepareAutomationWorktree(a, registry: self) else {
                    self.acquireRegistryLock()
                    self.inFlightAutomationIDs.remove(id)
                    self.lock.unlock()
                    self.automationStore.recordRun(id: id, status: "error: worktree create failed")
                    completion(.error("git worktree add failed"))
                    return
                }
                self.acquireRegistryLock()
                self.inFlightAutomationIDs.remove(id)
                if self.isShuttingDown {
                    self.lock.unlock()
                    Self.cleanupWorktree(WorktreeCleanup(path: prepared.path, parent: prepared.parentRepo))
                    completion(.error("Daemon shutting down"))
                    return
                }
                // Run Now works on a disabled automation (as in the non-worktree path); only a deleted one aborts.
                guard let fresh = self.automationStore.get(id: id) else {
                    self.lock.unlock()
                    Self.cleanupWorktree(WorktreeCleanup(path: prepared.path, parent: prepared.parentRepo))
                    completion(.error("Automation aborted"))
                    return
                }
                let ok = self.fireAutomationLocked(fresh, prepared: prepared)
                self.lock.unlock()
                if !ok {
                    Self.cleanupWorktree(WorktreeCleanup(path: prepared.path, parent: prepared.parentRepo))
                }
                completion(ok ? .ok : .error("Automation spawn failed"))
            }
            return true
        default:
            return false
        }
    }

    private func openWorkspaceProject(_ project: String, branch: String, create: Bool) -> IPCResponse {
        workspaceOpenLock.lock()
        defer { workspaceOpenLock.unlock() }
        let repo = URL(fileURLWithPath: project).standardizedFileURL.resolvingSymlinksInPath().path
        let manager = WorktreeManager()
        var isDirectory: ObjCBool = false
        guard !branch.isEmpty, !branch.hasPrefix("-"),
              FileManager.default.fileExists(atPath: repo + "/.git", isDirectory: &isDirectory), isDirectory.boolValue else {
            return .error("Project is unavailable or branch is invalid")
        }
        var checkouts = manager.list(repoPath: repo)
        var matches = checkouts.filter { $0.branch == branch && !$0.bare }
        guard matches.count <= 1 else { return .error("Branch has multiple checkouts") }
        var created: String?
        if matches.isEmpty {
            guard create else { return .error("Branch has no checkout; pass --create") }
            let existing = ProcessRunner.run(executable: "git", arguments: ["show-ref", "--verify", "--quiet", "refs/heads/" + branch], in: repo, timeout: 10).isSuccess
            guard let path = manager.create(repoPath: repo, sessionID: UUID().uuidString.lowercased(), branch: branch, checkoutExisting: existing) else {
                return .error("Could not create worktree for branch")
            }
            created = path
            checkouts = manager.list(repoPath: repo)
            matches = checkouts.filter { $0.branch == branch && !$0.bare }
            guard matches.count == 1 else {
                _ = manager.remove(repoPath: repo, worktreePath: path)
                return .error("Created checkout could not be verified")
            }
        }
        let checkout = URL(fileURLWithPath: matches[0].path).standardizedFileURL.resolvingSymlinksInPath().path
        guard manager.currentBranch(at: checkout) == branch else {
            if let created { _ = manager.remove(repoPath: repo, worktreePath: created) }
            return .error("Checkout branch changed or is unavailable")
        }
        let checkoutPaths = checkouts.map { URL(fileURLWithPath: $0.path).standardizedFileURL.resolvingSymlinksInPath().path }
            .sorted { $0.count > $1.count }
        acquireRegistryLock()
        let existing = editor.snapshot.workspaces.flatMap { workspace in
            workspace.sessions.filter { session in
                session.tabs.contains { tab in
                    let path = URL(fileURLWithPath: tab.worktreePath ?? tab.cwd).standardizedFileURL.resolvingSymlinksInPath().path
                    return checkoutPaths.first { path == $0 || path.hasPrefix($0 + "/") } == checkout
                }
            }.map { (workspace.id, $0.id) }
        }
        if existing.count > 1 {
            lock.unlock()
            return .error("Multiple sessions match this checkout")
        }
        if let match = existing.first {
            _ = editor.selectWorkspace(match.0)
            _ = editor.selectSession(workspaceID: match.0, sessionID: match.1)
            commit()
            lock.unlock()
            return .sessionID(match.1)
        }
        guard let workspaceID = editor.snapshot.activeWorkspaceID,
              let sessionID = editor.addSession(to: workspaceID, cwd: checkout, name: branch) else {
            lock.unlock()
            if let created { _ = manager.remove(repoPath: repo, worktreePath: created) }
            return .error("No active workspace")
        }
        if checkout != repo { editor.setWorktree(sessionID: sessionID, worktreePath: checkout, parentRepoPath: repo, taskName: nil) }
        ensureSessionSurfaces(sessionID: sessionID, shell: nil)
        commit()
        fireHookLocked(.afterNewSession)
        fireHookLocked(.sessionCreated)
        lock.unlock()
        return .sessionID(sessionID)
    }

    public func handle(_ request: IPCRequest) -> IPCResponse {
        if case let .sendReviewFeedback(feedback) = request { return sendReviewFeedback(feedback) }
        warmDirtyCacheIfNeeded(for: request)
        acquireRegistryLock()
        defer { lock.unlock() }
        switch request {
        case .openGitPanel, .activateGUIWindow, .setCopyMode:
            return .ok // intercepted at connection layer; never reaches here
        case .ccRunStart, .ccRunGet, .ccRunList, .ccRunCancel,
             .getAwakeStatus, .setManualAwake, .setTransientActivityHint, .reloadAwakeSettings, .resetStuckSleepDisabled:
            return .ok // intercepted at connection layer; never reaches here
        case .workspaceOpen:
            return .error("Workspace open requires asynchronous dispatch")
        case .ping:
            return .pong
        case .listWorkspaces:
            return .workspaces(editor.snapshot.workspaces.map {
                WorkspaceSummary(id: $0.id, name: $0.name, tabCount: $0.sessions.count)
            })
        case .listSurfaces:
            return .surfaces(editor.listSurfaces())
        case .listAgents:
            return .agents(editor.listAgents())
        case let .newWorkspace(name):
            let id = editor.addWorkspace(name: name)
            commit()
            return .workspaceID(id)
        case let .newSession(workspaceID, cwd, name, shell, worktreePath, parentRepoPath, taskName):
            guard let sessionID = editor.addSession(to: workspaceID, cwd: cwd, name: name) else {
                return .error("Workspace not found")
            }
            if let wt = worktreePath {
                editor.setWorktree(sessionID: sessionID, worktreePath: wt, parentRepoPath: parentRepoPath, taskName: taskName)
            }
            ensureSessionSurfaces(sessionID: sessionID, shell: shell)
            commit()
            fireHookLocked(.afterNewSession)
            fireHookLocked(.sessionCreated)
            return .sessionID(sessionID)
        case let .newSessionInGroup(targetSessionID, name):
            guard let sessionID = editor.addGroupedSession(groupWith: targetSessionID, name: name) else {
                return .error("Target session not found")
            }
            // Linked windows share live surfaces — ensure is an idempotent no-op for
            // them and a revival for any dead leaf.
            ensureSessionSurfaces(sessionID: sessionID, shell: nil)
            commit()
            fireHookLocked(.afterNewSession)
            fireHookLocked(.sessionCreated)
            return .sessionID(sessionID)
        case let .newTab(workspaceID, cwd, shell):
            guard let tabID = editor.addTab(to: workspaceID, cwd: cwd) else {
                return .error("Workspace not found")
            }
            ensureTabSurfaces(tabID: tabID, shell: shell)
            editor.propagateNewTabToGroup(tabID)   // grouped sessions share the window list
            commit()
            fireHookLocked(.afterNewTab)
            return .tabID(tabID)
        case let .newTabInWorkspace(named, cwd, shell):
            guard let workspaceID = editor.resolveWorkspaceID(nameOrID: named) else {
                return .error("Workspace not found: \(named)")
            }
            guard let tabID = editor.addTab(to: workspaceID, cwd: cwd) else {
                return .error("Could not create tab")
            }
            ensureTabSurfaces(tabID: tabID, shell: shell)
            editor.propagateNewTabToGroup(tabID)
            commit()
            fireHookLocked(.afterNewTab)
            return .tabID(tabID)
        case let .newSplit(tabID, paneID, direction, shell, before, explicitCwd):
            guard let workspace = editor.snapshot.workspaces.first(where: { ws in
                ws.sessions.contains { session in session.tabs.contains { $0.id == tabID } }
            }) else { return .error("Tab not found") }
            let tab = workspace.sessions.flatMap { $0.tabs }.first { $0.id == tabID }
            // Target-less split focuses the tab's active pane (falling back to its
            // first leaf), matching tmux's "split the current pane".
            let targetPane = paneID ?? tab?.activePaneID ?? tab?.rootPane.allPaneIDs().first
            guard let paneID = targetPane,
                  let newPaneID = editor.splitPane(
                      in: workspace.id,
                      tabID: tabID,
                      paneID: paneID,
                      direction: direction,
                      before: before
                  )
            else { return .error("Could not split pane") }
            if let surfaceID = editor.surfaceID(forPaneID: newPaneID) {
                // Prefer the tab's worktree path (a worktree Kouen created for the tab),
                // then the foreground process's live cwd (a worktree the *agent* created
                // itself by cd-ing in — the shell's own cwd stays at the repo root, so
                // without this the split lands on 'main' instead of the agent's branch),
                // then the pane's shell cwd, then the tab's stored cwd.
                let tabRef = editor.snapshot.workspaces
                    .flatMap { workspace in workspace.sessions.flatMap { $0.tabs } }
                    .first(where: { $0.id == tabID })
                let sourceSurface = editor.surfaceID(forPaneID: paneID)
                    .flatMap { sessions[$0.uuidString] }
                let foregroundCwd = sourceSurface?.probeForegroundCwd()?.cwd
                let sourceCwd = sourceSurface?.currentWorkingDirectory()
                let cwd = explicitCwd ?? tabRef?.worktreePath ?? foregroundCwd ?? sourceCwd ?? tabRef?.cwd
                _ = createOrEnsureSurface(
                    surfaceID: surfaceID.uuidString,
                    cwd: cwd,
                    shell: shell,
                    rows: 24,
                    cols: 80,
                    scrollbackBytes: nil,
                    freshlyCreated: true
                )
            }
            commit()
            fireHookLocked(.afterSplitPane, surfaceKey: editor.surfaceID(forPaneID: newPaneID)?.uuidString)
            return .paneID(newPaneID)
        case let .newSurface(tabID, paneID, shell):
            guard let surfaceID = editor.addSurface(tabID: tabID, paneID: paneID) else {
                return .error("Could not create surface")
            }
            let cwd = editor.snapshot.workspaces
                .flatMap { workspace in workspace.sessions.flatMap { $0.tabs } }
                .first(where: { $0.id == tabID })?
                .cwd
            _ = createOrEnsureSurface(
                surfaceID: surfaceID.uuidString,
                cwd: cwd,
                shell: shell,
                rows: 24,
                cols: 80,
                scrollbackBytes: nil
            )
            commit()
            return .surfaceID(surfaceID.uuidString)
        case let .selectPaneSurface(tabID, paneID, surfaceID):
            guard editor.selectPaneSurface(tabID: tabID, paneID: paneID, surfaceID: surfaceID) else {
                return .error("Surface not found in pane")
            }
            commit()
            return .ok
        case let .splitPaneSurface(tabID, sourcePaneID, surfaceID, targetPaneID, direction, beforeTarget):
            guard let newPaneID = editor.splitPaneSurface(
                tabID: tabID,
                sourcePaneID: sourcePaneID,
                surfaceID: surfaceID,
                targetPaneID: targetPaneID,
                direction: direction,
                beforeTarget: beforeTarget
            ) else {
                return .error("Could not split surface")
            }
            commit()
            fireHookLocked(.afterSplitPane, surfaceKey: surfaceID.uuidString)
            return .paneID(newPaneID)
        case let .selectWorkspace(id):
            guard editor.selectWorkspace(id) else { return .error("Workspace not found") }
            commit()
            return .ok
        case let .selectWorkspaceByName(name):
            guard let id = editor.resolveWorkspaceID(nameOrID: name) else {
                return .error("Workspace not found: \(name)")
            }
            guard editor.selectWorkspace(id) else { return .error("Workspace not found: \(name)") }
            commit()
            return .workspaceID(id)
        case let .selectSession(workspaceID, sessionID):
            guard editor.selectSession(workspaceID: workspaceID, sessionID: sessionID) else {
                return .error("Session not found")
            }
            commit()
            return .ok
        case let .selectTab(workspaceID, tabID):
            guard editor.selectTab(workspaceID: workspaceID, tabID: tabID) else {
                return .error("Tab not found")
            }
            commit()
            return .ok
        case let .reorderTab(workspaceID, tabID, toIndex):
            guard editor.reorderTab(workspaceID: workspaceID, tabID: tabID, toIndex: toIndex) else {
                return .error("Tab not found")
            }
            commit()
            return .ok
        case let .swapTab(workspaceID, tabID, withIndex):
            guard editor.swapTab(workspaceID: workspaceID, tabID: tabID, withIndex: withIndex) else {
                return .error("Tab not found")
            }
            commit()
            return .ok
        case let .reorderSession(workspaceID, sessionID, toIndex):
            guard editor.reorderSession(workspaceID: workspaceID, sessionID: sessionID, toIndex: toIndex) else {
                return .error("Session not found")
            }
            commit()
            return .ok
        case let .renumberWindows(sessionID):
            guard editor.renumberWindows(sessionID: sessionID) else {
                return .error("Session not found")
            }
            commit()
            return .ok
        case let .closeTab(tabID):
            // In-process/sync path (tests, internal callers): cleanup stays inline. The daemon's IPC
            // path goes through `handleOffLock`, which runs the same cleanup without this lock.
            let (response, cleanups) = closeTabLocked(tabID)
            for cleanup in cleanups { Self.cleanupWorktree(cleanup) }
            return response
        case let .closeSession(sessionID):
            // In-process/sync path (tests, internal callers): cleanup stays inline. The daemon's IPC
            // path goes through `handleOffLock`, which runs the same cleanup without this lock.
            let (response, cleanups) = closeSessionLocked(sessionID)
            for cleanup in cleanups { Self.cleanupWorktree(cleanup) }
            return response
        case let .closeWorkspace(id):
            let workspaceSessionIDs = editor.snapshot.workspaces
                .first(where: { $0.id == id })?
                .sessions.map(\.id) ?? []
            let closedSurfaces = editor.snapshot.workspaces
                .first(where: { $0.id == id })?
                .sessions
                .flatMap { $0.tabs }
                .flatMap { $0.rootPane.allSurfaceIDs().map(\.uuidString) } ?? []
            guard editor.closeWorkspace(id) else { return .error("Cannot close workspace") }
            closeSurfaces(closedSurfaces)
            for sessionID in workspaceSessionIDs { environmentStore.clearSession(sessionID.uuidString) }
            commit()
            return .ok
        case let .setTheme(name):
            editor.setTheme(name)
            commit()
            return .ok
        case let .setKeepSessionsOnQuit(value):
            editor.setKeepSessionsOnQuit(value)
            commit()
            return .ok
        case let .setSessionPersistent(sessionID, persistent):
            guard editor.setSessionPersistent(sessionID, persistent) else {
                return .error("Session not found")
            }
            commit()
            return .ok
        case let .setTabPersistent(tabID, persistent):
            guard editor.setTabPersistent(tabID, persistent) else {
                return .error("Tab not found")
            }
            commit()
            return .ok
        case let .setTabWorktree(tabID, worktreePath, parentRepoPath, taskName):
            guard editor.setTabWorktree(tabID, worktreePath: worktreePath, parentRepoPath: parentRepoPath, taskName: taskName) else {
                return .error("Tab not found")
            }
            commit()
            return .ok
        case .closeEphemeralSessions:
            // Close each ephemeral session inline (NOT via re-entrant handle(.closeSession),
            // which would deadlock on the non-recursive `lock` we already hold). Same helpers
            // the .closeSession case uses, so PTYs are killed and the layout stays consistent.
            let ids = editor.ephemeralSessionIDs()
            // Unpinned tabs kept alive only by a pinned sibling: close them individually so a
            // pinned tab keeps just itself (and its session container) across a clean quit.
            let tabIDs = editor.ephemeralTabIDs()
            guard !ids.isEmpty || !tabIDs.isEmpty else { return .ok }
            for sessionID in ids {
                let closedSurfaces = editor.snapshot.workspaces
                    .flatMap(\.sessions)
                    .first(where: { $0.id == sessionID })?
                    .tabs
                    .flatMap { $0.rootPane.allSurfaceIDs().map(\.uuidString) } ?? []
                guard editor.closeSession(sessionID) else { continue }
                closeSurfaces(closedSurfaces)
                environmentStore.clearSession(sessionID.uuidString)
            }
            for tabID in tabIDs {
                // Gather the tab's surfaces before removing it from the layout (mirrors the
                // session loop above), then kill those PTYs.
                let closedSurfaces = editor.snapshot.workspaces
                    .flatMap(\.sessions).flatMap(\.tabs)
                    .first(where: { $0.id == tabID })?
                    .rootPane.allSurfaceIDs().map(\.uuidString) ?? []
                guard editor.closeTab(tabID) else { continue }
                closeSurfaces(closedSurfaces)
            }
            ensureAllSnapshotSurfaces()
            commit()
            return .ok
        case let .send(surfaceID, text, origin):
            if let rejection = checkWriteOriginLocked(surfaceID: surfaceID, origin: origin) { return rejection }
            guard let session = sessions[surfaceID] else {
                return .error("Surface not found")
            }
            session.write(text)
            if clearWaitingStatusLocked(surfaceKey: surfaceID) { commit(immediate: false) }
            return .ok
        case let .inspectReviewFeedbackTarget(surfaceID, agentPID):
            guard let (pty, agent, idle) = reviewFeedbackAgentLocked(surfaceID),
                  agent.pid == agentPID, idle, let target = pty.reviewTarget(for: agent) else {
                return .reviewFeedbackDelivery(.targetChanged)
            }
            return .reviewFeedbackTarget(target)
        case .sendReviewFeedback:
            return .reviewFeedbackDelivery(.invalidPayload) // dispatched before taking the lock
        case let .sendData(surfaceID, data, origin):
            if let rejection = checkWriteOriginLocked(surfaceID: surfaceID, origin: origin) { return rejection }
            guard let session = sessions[surfaceID] else {
                return .error("Surface not found")
            }
            session.write(data)
            if clearWaitingStatusLocked(surfaceKey: surfaceID) { commit(immediate: false) }
            return .ok
        case let .notify(surfaceID, title, body):
            let notification = AgentNotification(
                surfaceID: UUID(uuidString: surfaceID),
                daemonSurfaceID: surfaceID,
                title: title,
                body: body
            )
            NotificationBus.shared.post(notification)
            markWaiting(surfaceKey: surfaceID, text: body)
            commit(immediate: false)
            fireHookLocked(.notificationPosted, surfaceKey: surfaceID)
            return .ok
        case let .notifyDone(surfaceID, title, body):
            let notification = AgentNotification(
                surfaceID: UUID(uuidString: surfaceID),
                daemonSurfaceID: surfaceID,
                title: title,
                body: body
            )
            NotificationBus.shared.post(notification)
            markDone(surfaceKey: surfaceID, text: body)
            commit(immediate: false)
            fireHookLocked(.notificationPosted, surfaceKey: surfaceID)
            // P46 Phase 3: a Stop-hook "turn finished normally" is the closest signal this daemon
            // has to "one agent tool-execution cycle completed" — snapshot the working tree so
            // `kouen undo` has something to revert to. Off the registry lock (hookQueue): `git
            // add -A` over a large/dirty tree must never block other IPC while it runs.
            let verifyOnTurn = optionStore.get("verify-on-turn")?.boolValue ?? false
            if let match = editor.tab(forSurfaceKey: surfaceID),
               let cwd = editor.snapshot.workspaces.first(where: { $0.id == match.workspaceID })?
                   .sessions.flatMap(\.tabs).first(where: { $0.id == match.tabID })?.cwd {
                hookQueue.async { [weak self] in
                    guard let self else { return }
                    _ = CheckpointManager().create(cwd: cwd, session: surfaceID)
                    // P46 Phase 4, Tier 1: opt-in (`set-option -g verify-on-turn on`) — a fast
                    // syntax/build command discovered from the project's own marker file (e.g.
                    // `swift build`, `cargo check`) is still a real process with real cost, and
                    // running one automatically after every single turn on every project is too
                    // invasive a default. Nil (unrecognized project) is silently skipped either
                    // way, never reported as a failure.
                    guard verifyOnTurn else { return }
                    if let result = VerificationRunner().tier1SyntaxCheck(cwd: cwd), !result.passed {
                        let summary = "Build/syntax check failed (\(result.command))"
                        self.monitorLock.lock()
                        self.lastVerificationOutput[surfaceID] = result.output
                        self.monitorLock.unlock()
                        // Setting `.error` (below) is what the GUI actually alerts on —
                        // `NotificationCoordinator` cross-process-alerts by diffing snapshot
                        // status, not by observing this daemon process's own in-process
                        // `NotificationBus` (a separate singleton instance in a separate process,
                        // can't observe this one). No separate notification call needed here.
                        self.markVerificationFailed(surfaceKey: surfaceID, summary: summary)
                    }
                }
            }
            return .ok
        case let .setSubagentHint(surfaceID, kind, active):
            if active {
                AgentDetector.registerSubagentHint(kind: kind, forSurfaceKey: surfaceID)
            } else {
                AgentDetector.clearSubagentHint(forSurfaceKey: surfaceID)
            }
            // Apply immediately rather than waiting for the next scan tick (up to 30s idle
            // cadence) — a hook push should feel near-instant, unlike the proc-scan fallback.
            editor.setSubagents(AgentDetector.mergedSubagents(forSurfaceKey: surfaceID), forSurfaceKey: surfaceID)
            commit()
            return .ok
        case let .clearNotification(surfaceID):
            if let uuid = UUID(uuidString: surfaceID) {
                editor.clearTabNotification(surfaceID: uuid)
            }
            commit(immediate: false)
            return .ok
        case let .updateTabTitle(surfaceID, title):
            // OSC/program-driven rename. Honor `allow-rename` (global) and the
            // per-tab `automatic-rename` flag — a manual `rename-tab` turns the
            // latter off so the chosen name sticks (tmux semantics).
            if let uuid = UUID(uuidString: surfaceID),
               optionStore.get("allow-rename")?.boolValue ?? true,
               automaticRenameEnabled(forSurfaceKey: surfaceID) {
                // Strip tool-injected suffixes like " (kiro-cli-term)" that Kiro
                // appends to the shell title via OSC 2 — they leak internal process
                // names into the UI and add no user value.
                let cleaned = title.replacing(#/ \(kiro-cli[^)]*\)/#, with: "")
                editor.updateTabTitle(surfaceID: uuid, title: cleaned)
                commit()
                fireHookLocked(.windowRenamed, surfaceKey: surfaceID)
            }
            return .ok
        case let .setPaneLabel(surfaceID, label):
            guard let uuid = UUID(uuidString: surfaceID) else { return .error("Invalid surface id") }
            guard editor.setPaneLabel(surfaceID: uuid, label: label) else { return .error("Pane surface not found") }
            commit()
            return .ok
        case let .updateTabCwd(surfaceID, path):
            if let uuid = UUID(uuidString: surfaceID) {
                editor.updateTabCwd(surfaceID: uuid, path: path)
                commit(immediate: false)
            }
            return .ok
        case let .updateTabGitBranch(workspaceID, tabID, branch):
            editor.updateTabMetadata(workspaceID: workspaceID, tabID: tabID, gitBranch: branch, cwd: nil)
            commit()
            return .ok
        case let .notifyMCPActivity(surfaceID, _):
            if let uuid = UUID(uuidString: surfaceID) {
                editor.stampMCPActivity(surfaceID: uuid, at: Date())
                commit()
            }
            return .ok
        case let .getVerificationOutput(surfaceID):
            monitorLock.lock()
            let output = lastVerificationOutput[surfaceID] ?? ""
            monitorLock.unlock()
            return .text(output)
        case .getSnapshot:
            return .snapshot(snapshotWithLivePIDsLocked())
        case let .createSurface(cwd, shell):
            let surfaceID = UUID().uuidString
            return createOrEnsureSurface(
                surfaceID: surfaceID,
                cwd: cwd,
                shell: shell,
                rows: 24,
                cols: 80,
                scrollbackBytes: nil,
                freshlyCreated: true
            ).map { .surfaceID($0) } ?? .error("Failed to launch shell")
        case let .ensureSurface(surfaceID, cwd, shell, rows, cols, scrollbackBytes):
            return createOrEnsureSurface(
                surfaceID: surfaceID,
                cwd: cwd,
                shell: shell,
                rows: rows,
                cols: cols,
                scrollbackBytes: scrollbackBytes
            ).map { _ in .ok } ?? .error("Failed to launch shell")
        case .attachSurface:
            return .ok
        case let .sendKeys(surfaceID, keys, origin):
            if let rejection = checkWriteOriginLocked(surfaceID: surfaceID, origin: origin) { return rejection }
            let bytes = KeyTokenParser.encode(keys: keys)
            if let session = sessions[surfaceID] {
                session.write(bytes)
                if clearWaitingStatusLocked(surfaceKey: surfaceID) { commit(immediate: false) }
                return .ok
            }
            return .error("Surface not found")
        case let .capturePane(surfaceID, includeScrollback):
            if let session = sessions[surfaceID] {
                let text = session.captureScrollback(includeHistory: includeScrollback)
                return .text(text)
            }
            return .error("Surface not found")
        case let .closeSurface(surfaceID):
            closeSurfaces([surfaceID])
            return .ok
        case let .capturePaneRange(surfaceID, start, end, escapeSequences, joinWrapped):
            guard let session = sessions[surfaceID] else { return .error("Surface not found") }
            // `-e` keeps the program's original escapes (raw byte stream); plain capture
            // reconstructs the actual on-screen grid, with `-J` joining soft-wrapped rows.
            if escapeSequences {
                return .text(session.captureRange(start: start, end: end, escapeSequences: true))
            }
            return .text(session.captureGrid(start: start, end: end, joinWrapped: joinWrapped))
        case let .getBlock(surfaceID, blockID):
            guard let session = sessions[surfaceID] else { return .error("Surface not found") }
            return .blockInfo(session.block(id: blockID))
        case let .pipePane(surfaceID, shellCommand):
            guard sessions[surfaceID] != nil else { return .error("Surface not found") }
            if let shellCommand, !shellCommand.isEmpty {
                startPipe(surfaceID: surfaceID, shellCommand: shellCommand)
            } else {
                stopPipe(surfaceID: surfaceID)
            }
            return .ok
        case let .linkWindow(tabID, targetSessionID):
            guard let newTabID = editor.linkWindow(tabID, toSessionID: targetSessionID) else {
                return .error("Could not link window (tab or target session not found)")
            }
            ensureAllSnapshotSurfaces()
            commit()
            fireHookLocked(.windowLinked)
            return .tabID(newTabID)
        case let .unlinkWindow(tabID):
            let removed = editor.snapshot.workspaces
                .flatMap { $0.sessions }.flatMap { $0.tabs }
                .first(where: { $0.id == tabID })?
                .rootPane.allSurfaceIDs().map(\.uuidString) ?? []
            guard editor.unlinkWindow(tabID) else { return .error("Window is not linked") }
            closeSurfaces(removed)   // ref-counted: shared surfaces survive
            commit()
            fireHookLocked(.windowUnlinked)
            return .ok
        case let .killPane(paneID):
            let primarySurfaceID = editor.surfaceID(forPaneID: paneID)?.uuidString
            let killedSurfaceIDs = editor.surfaceIDs(forPaneID: paneID).map(\.uuidString)
            guard editor.killPane(paneID) else { return .error("Pane not found") }
            if !killedSurfaceIDs.isEmpty { closeSurfaces(killedSurfaceIDs) }
            commit()
            fireHookLocked(.afterKillPane, surfaceKey: primarySurfaceID ?? killedSurfaceIDs.first)
            return .ok
        case let .swapPanes(srcID, dstID):
            guard editor.swapPanes(srcID, dstID) else { return .error("Panes not found") }
            commit()
            return .ok
        case let .resizePane(paneID, direction, amount):
            guard editor.resizePane(paneID, direction: direction, amount: amount) else {
                return .error("Pane not found")
            }
            commit()
            fireHookLocked(.afterResizePane, surfaceKey: editor.surfaceID(forPaneID: paneID)?.uuidString)
            return .ok
        case let .resizePaneRatio(tabID, firstPaneID, secondPaneID, ratio):
            guard editor.setSplitRatio(
                tabID: tabID,
                firstPaneID: firstPaneID,
                secondPaneID: secondPaneID,
                ratio: ratio
            ) else {
                return .error("Split not found")
            }
            commit()
            fireHookLocked(.afterResizePane)
            return .ok
        case let .zoomPane(paneID):
            guard editor.zoomPane(paneID) else { return .error("Pane not found") }
            commit()
            return .ok
        case let .renameTab(tabID, name):
            guard editor.renameTab(tabID, name: name) else { return .error("Tab not found") }
            // A manual rename sticks: turn off automatic-rename for this tab so a
            // later OSC title doesn't clobber the chosen name.
            optionStore.set(.bool(false), key: "automatic-rename", scope: .tab, target: tabID.uuidString)
            commit()
            // Hook context follows the RENAMED tab (a `-t` can name a non-active one),
            // like the OSC automatic-rename path — never the focused tab's.
            fireHookLocked(.windowRenamed, surfaceKey: editor.snapshot.workspaces
                .flatMap { $0.sessions.flatMap(\.tabs) }
                .first(where: { $0.id == tabID })?
                .rootPane.allSurfaceIDs().first?.uuidString)
            return .ok
        case let .renameSession(sessionID, name):
            guard editor.renameSession(sessionID, name: name) else { return .error("Session not found") }
            commit()
            // Same misroute class: format against the RENAMED session's active tab.
            let renamed = editor.snapshot.workspaces.flatMap(\.sessions).first { $0.id == sessionID }
            fireHookLocked(.sessionRenamed, surfaceKey: (renamed?.activeTab ?? renamed?.tabs.first)?
                .rootPane.allSurfaceIDs().first?.uuidString)
            return .ok
        case let .renameWorkspace(workspaceID, name):
            guard editor.renameWorkspace(workspaceID, name: name) else { return .error("Workspace not found") }
            commit()
            return .ok
        case let .detectAgent(surfaceID):
            return .agentInfo(AgentDetector.snapshot(forSurfaceKey: surfaceID))
        case let .subscribeSurfaceOutput(surfaceID, _):
            return subscribe(surfaceID: surfaceID)
        case .subscribeSnapshot:
            // FD-level streaming, owned by DaemonServer (intercepted before reaching
            // the registry); the stub keeps the switch exhaustive.
            return .error("subscribeSnapshot must be handled by DaemonServer")
        case .waitFor:
            // Socket-layer blocking primitive, owned by DaemonServer (intercepted before
            // the registry so it never blocks this lock); stub keeps the switch exhaustive.
            return .error("wait-for must be handled by DaemonServer")
        case .cancelSubscription:
            // Per-client cancel is owned by DaemonServer (it knows which connection asked and
            // releases only that client's token). Reaching here means a caller bypassed the server
            // — do nothing rather than wiping EVERY subscriber on the surface (the old global
            // `cancelSubscription(token: nil)` dropped other clients' streams too).
            return .ok
        case let .replayScrollback(surfaceID, fromSequence):
            guard let session = sessions[surfaceID] else { return .text("") }
            return .text(session.replay(fromSequence: fromSequence))
        case let .replayScrollbackSequenced(surfaceID, fromSequence):
            // A missing surface still answers (empty replay at sequence 0) so the gap-free attach
            // path gets a usable boundary instead of mistaking it for an old-daemon `.error`.
            guard let session = sessions[surfaceID] else { return .replayResult(text: "", endSequence: 0) }
            let result = session.replayWithEndSequence(fromSequence: fromSequence)
            return .replayResult(text: result.text, endSequence: result.endSequence)
        case let .resizeSurface(surfaceID, rows, cols):
            sessions[surfaceID]?.resize(rows: rows, cols: cols)
            return .ok
        case .detachSurface:
            // Per-client detach is owned by DaemonServer, which knows *which* connection asked
            // and releases only that client's subscription + size vote. The registry can't see
            // the client, so the socket path is intercepted upstream; reaching here would mean a
            // caller bypassed the server — do nothing (the old code wiped *every* subscriber on
            // the surface via cancelSubscription(token: nil), which dropped other clients too).
            return .ok
        case .identifyClient, .listClients, .detachClient, .daemonStats:
            // Client lifecycle and aggregate stats are owned by the DaemonServer
            // layer (it tracks FDs). Server intercepts these before reaching the
            // registry; the stubs here exist only to keep the switch exhaustive.
            return .error("Client lifecycle requests must be handled by DaemonServer")
        case let .setBuffer(name, data):
            guard let final = bufferStore.set(data, name: name) else {
                return .error("set-buffer: payload exceeds the paste-buffer size limit")
            }
            return .text(final)
        case let .getBuffer(name):
            let buffer: PasteBufferStore.Buffer?
            if let name { buffer = bufferStore.get(name) }
            else { buffer = bufferStore.mostRecent() }
            guard let buffer else { return .error("Buffer not found") }
            return .buffer(BufferSummary(
                name: buffer.name,
                byteCount: buffer.data.count,
                preview: buffer.preview,
                createdAt: buffer.createdAt,
                data: buffer.data
            ))
        case .listBuffers:
            let summaries = bufferStore.list().map {
                BufferSummary(name: $0.name, byteCount: $0.data.count, preview: $0.preview, createdAt: $0.createdAt)
            }
            return .buffers(summaries)
        case let .deleteBuffer(name):
            return bufferStore.delete(name) ? .ok : .error("Buffer not found")
        case let .taskList(sessionID):
            let summaries = taskStore.list(sessionID: sessionID).map(Self.taskSummary)
            return .tasks(summaries)
        case let .taskGet(id):
            return .taskInfo(taskStore.get(id: id).map(Self.taskSummary))
        case let .taskCreate(sessionID, title):
            // Captured once, here, because it's the only point this is ever knowable — the
            // owning session can (and per design routinely does) close later, at which point
            // there is no other way to recover which project the Task came from.
            let cwd = editor.snapshot.workspaces
                .flatMap { $0.sessions }
                .first(where: { $0.id == sessionID })?
                .activeTab?.cwd
            let task = taskStore.create(sessionID: sessionID, title: title, cwd: cwd)
            onTasksChanged?()
            return .taskInfo(Self.taskSummary(task))
        case let .taskUpdate(id, title, done, status):
            let coreStatus = status.flatMap { KouenTaskStatus(rawValue: $0.rawValue) }
            do {
                guard let updated = try taskStore.update(id: id, title: title, done: done, status: coreStatus)
                else {
                    return .error("Task not found")
                }
                onTasksChanged?()
                return .taskInfo(Self.taskSummary(updated))
            } catch TaskStoreError.conflictingState(let done, let status) {
                return .error("Conflicting task state: done=\(done) conflicts with status='\(status.rawValue)'")
            } catch {
                return .error("Task update failed: \(error.localizedDescription)")
            }
        case let .taskDelete(id):
            guard taskStore.delete(id: id) else { return .error("Task not found") }
            onTasksChanged?()
            return .ok
        case .worktreeList, .worktreeCreate, .worktreeRemove:
            return Self.worktreeResponse(for: request, registry: self) ?? .error("unsupported request")
        case .automationList:
            return .automations(automationStore.list().map(Self.automationSummary))
        case let .automationGet(id):
            return .automationInfo(automationStore.get(id: id).map(Self.automationSummary))
        case let .automationCreate(repoPath, workspaceID, agent, prompt, intervalMinutes, schedule, options):
            let resultingMode = (options?.workspaceMode == "worktree") ? "worktree" : "current"
            let resultingSessionMode = (options?.sessionMode == "reuse") ? "reuse" : "fresh"
            if let err = Self.validateAutomationInputs(
                schedule: schedule, options: options,
                resultingRepoPath: repoPath, resultingMode: resultingMode,
                resultingAgent: agent, resultingSessionMode: resultingSessionMode
            ) {
                return .error(err)
            }
            let automation = automationStore.create(
                repoPath: repoPath, workspaceID: workspaceID, agent: agent, prompt: prompt,
                intervalMinutes: intervalMinutes,
                schedule: schedule,
                options: options ?? AutomationOptions()
            )
            return .automationInfo(Self.automationSummary(automation))
        case let .automationUpdate(id, repoPath, agent, prompt, intervalMinutes, schedule, options):
            let existing = automationStore.get(id: id)
            let resultingRepo = repoPath ?? existing?.repoPath ?? ""
            let resultingAgent = agent ?? existing?.agent ?? ""
            let resultingMode: String
            if let wm = options?.workspaceMode {
                resultingMode = wm == "worktree" ? "worktree" : "current"
            } else {
                resultingMode = existing?.effectiveWorkspaceMode ?? "current"
            }
            let resultingSessionMode: String
            if let sm = options?.sessionMode {
                resultingSessionMode = sm == "reuse" ? "reuse" : "fresh"
            } else {
                resultingSessionMode = existing?.effectiveSessionMode ?? "fresh"
            }
            if let err = Self.validateAutomationInputs(
                schedule: schedule, options: options,
                resultingRepoPath: resultingRepo, resultingMode: resultingMode,
                resultingAgent: resultingAgent, resultingSessionMode: resultingSessionMode
            ) {
                return .error(err)
            }
            guard let updated = automationStore.update(
                id: id, repoPath: repoPath, agent: agent, prompt: prompt, intervalMinutes: intervalMinutes,
                schedule: schedule,
                options: options
            ) else {
                return .error("Automation not found")
            }
            return .automationInfo(Self.automationSummary(updated))
        case let .automationDelete(id):
            return automationStore.delete(id: id) ? .ok : .error("Automation not found")
        case let .automationSetEnabled(id, enabled):
            guard let updated = automationStore.setEnabled(id: id, enabled: enabled) else {
                return .error("Automation not found")
            }
            return .automationInfo(Self.automationSummary(updated))
        case let .automationRunNow(id):
            guard let automation = automationStore.get(id: id) else {
                return .error("Automation not found")
            }
            if automation.effectiveWorkspaceMode == "worktree" {
                return .error("worktree jobs run through handleOffLock")
            }
            if isAutomationActiveLocked(id, now: clock()) {
                automationStore.recordRun(id: id, status: "skipped: previous run active")
                return .error("Automation already running")
            }
            return fireAutomationLocked(automation) ? .ok : .error("Automation spawn failed")
        case .routingRuleList:
            return .routingRules(routingRuleStore.list().map(Self.routingRuleSummary))
        case let .routingRuleGet(id):
            return .routingRuleInfo(routingRuleStore.get(id: id).map(Self.routingRuleSummary))
        case let .routingRuleCreate(kind, pattern, targetAgent, enabled):
            guard let ruleKind = AgentRoutingRule.Kind(rawValue: kind) else {
                return .error("Unknown rule kind '\(kind)'. Valid values: path, stack")
            }
            guard let agentKind = AgentKind(rawValue: targetAgent) else {
                return .error("Unknown agent '\(targetAgent)'")
            }
            let rule = routingRuleStore.create(kind: ruleKind, pattern: pattern, targetAgent: agentKind, enabled: enabled)
            return .routingRuleInfo(Self.routingRuleSummary(rule))
        case let .routingRuleUpdate(id, kind, pattern, targetAgent, enabled):
            // `kind` is immutable once created (path vs stack rules order independently) —
            // accepted here only so the wire shape matches Create's, but ignored on update.
            _ = kind
            var resolvedAgent: AgentKind?
            if let targetAgent {
                guard let k = AgentKind(rawValue: targetAgent) else {
                    return .error("Unknown agent '\(targetAgent)'")
                }
                resolvedAgent = k
            }
            guard let updated = routingRuleStore.update(
                id: id, pattern: pattern, targetAgent: resolvedAgent, enabled: enabled
            ) else {
                return .error("Routing rule not found")
            }
            return .routingRuleInfo(Self.routingRuleSummary(updated))
        case let .routingRuleDelete(id):
            return routingRuleStore.delete(id: id) ? .ok : .error("Routing rule not found")
        case let .routingRuleReorder(kind, orderedIDs):
            guard let ruleKind = AgentRoutingRule.Kind(rawValue: kind) else {
                return .error("Unknown rule kind '\(kind)'. Valid values: path, stack")
            }
            let reordered = routingRuleStore.reorder(kind: ruleKind, orderedIDs: orderedIDs)
            return .routingRules(reordered.map(Self.routingRuleSummary))
        case .savedLayoutList:
            return .savedLayouts(savedLayoutStore.list())
        case let .savedLayoutSave(name, tabID):
            guard let tab = editor.snapshot.workspaces
                .flatMap({ $0.sessions.flatMap { $0.tabs } })
                .first(where: { $0.id == tabID })
            else {
                return .error("Tab not found")
            }
            let saved = savedLayoutStore.create(name: name, shape: tab.rootPane.paneLayoutShape)
            return .savedLayoutInfo(saved)
        case let .savedLayoutDelete(id):
            return savedLayoutStore.delete(id: id) ? .ok : .error("Saved layout not found")
        case let .pasteBuffer(surfaceID, name, bracketed):
            guard let session = sessions[surfaceID] else { return .error("Surface not found") }
            let buffer: PasteBufferStore.Buffer?
            if let name { buffer = bufferStore.get(name) }
            else { buffer = bufferStore.mostRecent() }
            guard let buffer else { return .error("Buffer not found") }
            if bracketed {
                // tmux `paste-buffer -p`: wrap in bracketed-paste markers so the
                // program treats it as a single pasted block (DECSET 2004).
                var out = Data("\u{1b}[200~".utf8)
                out.append(buffer.data)
                out.append(Data("\u{1b}[201~".utf8))
                session.write(out)
            } else {
                session.write(buffer.data)
            }
            return .ok
        case let .selectPaneDirectional(currentPaneID, direction):
            let target: Command.PaneTarget
            switch direction {
            case .left: target = .left
            case .right: target = .right
            case .up: target = .up
            case .down: target = .down
            }
            guard let neighbor = editor.directionalNeighbor(of: currentPaneID, direction: target) else {
                return .error("No neighbor in that direction")
            }
            // Persist the new focus server-side so every client agrees on the active
            // pane (not just the caller). Best-effort: the neighbor is in the same tab.
            if let loc = editor.tab(containingPaneID: neighbor) {
                _ = editor.setActivePane(workspaceID: loc.workspaceID, tabID: loc.tabID, paneID: neighbor)
                commit()
            }
            return .paneID(neighbor)
        case let .selectPane(tabID, paneID):
            guard let loc = editor.tab(containingPaneID: paneID), loc.tabID == tabID else {
                return .error("Pane not found in tab")
            }
            guard editor.setActivePane(workspaceID: loc.workspaceID, tabID: tabID, paneID: paneID) else {
                return .error("Could not select pane")
            }
            commit()
            return .ok
        case let .applyLayout(tabID, layout, mainPaneID):
            guard let template = LayoutTemplate(rawValue: layout) else {
                return .error("Unknown layout: \(layout)")
            }
            guard editor.applyLayout(tabID: tabID, layout: template, mainPaneID: mainPaneID) else {
                return .error("Tab not found or has fewer than 2 panes")
            }
            commit()
            fireHookLocked(.windowLayoutChanged)
            return .ok
        case let .nextLayout(tabID):
            // No per-tab "last layout" memory yet (lands in Phase 6 with the
            // option store); we cycle from `evenHorizontal` each call. That's
            // already a useful "give me a different layout" gesture.
            guard editor.applyLayout(tabID: tabID, layout: .evenHorizontal.next(), mainPaneID: nil) else {
                return .error("Tab not found")
            }
            commit()
            fireHookLocked(.windowLayoutChanged)
            return .ok
        case let .previousLayout(tabID):
            guard editor.applyLayout(tabID: tabID, layout: .evenHorizontal.previous(), mainPaneID: nil) else {
                return .error("Tab not found")
            }
            commit()
            fireHookLocked(.windowLayoutChanged)
            return .ok
        case let .rotatePanes(tabID, forward):
            guard editor.rotatePanes(tabID: tabID, forward: forward) else {
                return .error("Tab not found")
            }
            commit()
            fireHookLocked(.windowLayoutChanged)
            return .ok
        case let .breakPane(paneID):
            guard let newTab = editor.breakPane(paneID: paneID) else {
                return .error("Cannot break pane (only pane in tab, or pane not found)")
            }
            commit()
            return .tabID(newTab)
        case let .joinPane(source, dest, direction, before):
            guard let newPane = editor.joinPane(sourcePaneID: source, destPaneID: dest, direction: direction, before: before) else {
                return .error("Cannot join pane")
            }
            commit()
            return .paneID(newPane)
        case let .respawnPane(surfaceID, keepHistory):
            // Last-known tab cwd as the fallback: after a natural shell exit there is no
            // live PID left to probe, and respawning into $HOME instead of where the user
            // was working would lose their place.
            let surfaceTab = editor.tab(forSurfaceKey: surfaceID)
            var fallbackCwd: String?
            if let match = surfaceTab {
                fallbackCwd = editor.snapshot.workspaces
                    .first(where: { $0.id == match.workspaceID })?
                    .sessions.flatMap { $0.tabs }
                    .first(where: { $0.id == match.tabID })?
                    .cwd
            }
            if let session = sessions[surfaceID] {
                session.respawn(clearHistory: !keepHistory, fallbackCwd: fallbackCwd)
                return .ok
            }
            // A naturally-exited `remain-on-exit` pane keeps its dead leaf in the layout, but its
            // RealPty was dropped from `sessions` on exit — so respawn-pane (whose entire purpose is
            // reviving such a pane) must recreate the surface rather than fail "Surface not found".
            // Only when the dead leaf still resolves; an unknown surface is a real error.
            guard surfaceTab != nil else { return .error("Surface not found") }
            let scrollbackURL = KouenPaths.scrollbackFileURL(forSurfaceID: surfaceID)
            var reviveScrollbackBytes: Int?
            if keepHistory {
                // Size the revived scrollback cap to at least the on-disk history (and the usual
                // default floor) so reviving never TRIMS scrollback a normal reattach would keep:
                // createOrEnsureSurface's nil default (1 MiB) would otherwise compact a larger
                // persisted log on load. The live-respawn path above keeps the original cap; this
                // is the dead-pane equivalent.
                let onDisk = (try? FileManager.default.attributesOfItem(atPath: scrollbackURL.path)[.size]) as? Int ?? 0
                reviveScrollbackBytes = onDisk > 0 ? max(onDisk, 1024 * 1024) : nil
            } else {
                // Honor `-k`: drop the persisted scrollback before the revived surface seeds its ring
                // from disk, so it starts clean. The RealPty that normally owns this file is gone, so
                // delete it directly; the default cap is fine on a now-empty history.
                try? FileManager.default.removeItem(at: scrollbackURL)
            }
            guard createOrEnsureSurface(surfaceID: surfaceID, cwd: fallbackCwd, shell: nil,
                                        rows: 24, cols: 80, scrollbackBytes: reviveScrollbackBytes) != nil else {
                return .error("Could not respawn surface")
            }
            return .ok
        case let .retrySurfaceRecovery(surfaceID):
            return retrySurfaceRecoveryLocked(surfaceID: surfaceID)
        case let .startFreshSurfaceRecovery(surfaceID):
            return startFreshSurfaceRecoveryLocked(surfaceID: surfaceID)
        case let .dismissSurfaceRecovery(surfaceID):
            return dismissSurfaceRecoveryLocked(surfaceID: surfaceID)
        case let .clearHistory(surfaceID):
            if let session = sessions[surfaceID] {
                session.clearHistory()
                return .ok
            }
            return .error("Surface not found")

        case let .resizeWindow(tabID, rows, cols):
            // Resize all surfaces in the tab to the given dimensions (resize-window override).
            let surfaceIDs = editor.snapshot.workspaces
                .flatMap { $0.sessions }.flatMap { $0.tabs }
                .first(where: { $0.id == tabID })?
                .rootPane.allSurfaceIDs().map(\.uuidString) ?? []
            for sid in surfaceIDs {
                sessions[sid]?.resize(rows: rows, cols: cols)
            }
            return surfaceIDs.isEmpty ? .error("Tab not found") : .ok

        case let .setOption(scopeRaw, target, key, raw):            guard let scope = OptionStore.Scope(rawValue: scopeRaw) else {
                return .error("Unknown option scope: \(scopeRaw)")
            }
            // The on-disk key joins scope:target:key with colons; a colon in the option name or
            // target would mis-parse on read-back. Option names and ID targets never contain one,
            // so reject it rather than silently corrupt the store.
            guard !key.contains(":"), !(target?.contains(":") ?? false) else {
                return .error("Option name/target must not contain ':'")
            }
            // Scoped reads resolve by exact target and only fall back toward broader scopes —
            // a nil-target non-global option is stored but unreachable by every read path.
            // Reject it (defense in depth behind the CLI's own -T requirement).
            guard scope == .global || target != nil else {
                return .error("\(scopeRaw) scope requires a target")
            }
            optionStore.set(.init(parsing: raw), key: key, scope: scope, target: target)
            // Nudge snapshot subscribers (the attach-window compositor) so a runtime option
            // change — status-*, mouse, pane-style, mode-keys — reaches attached clients instead
            // of being stuck at their startup values. Re-uses the snapshot push as a generic
            // "re-read server state" signal (revision unchanged; clients re-pull options).
            onSnapshotCommitted?(editor.snapshot.revision)
            return .ok
        case let .showOptions(scopeRaw):
            let scope = scopeRaw.flatMap(OptionStore.Scope.init(rawValue:))
            let entries = optionStore.snapshot(scope: scope).map { key, value in
                OptionEntry(scope: key.scope.rawValue, target: key.target, key: key.key, value: value.stringValue)
            }
            return .options(entries)
        case let .setEnvironment(sessionID, key, value):
            environmentStore.set(value, key: key, sessionID: sessionID?.uuidString)
            return .ok
        case let .showEnvironment(sessionID):
            let entries = environmentStore.entries(sessionID: sessionID?.uuidString).map { entry in
                OptionEntry(scope: entry.scope, target: sessionID?.uuidString, key: entry.key, value: entry.value)
            }
            return .options(entries)
        case let .bindHook(eventRaw, source, condition):
            guard let event = HookEvent(rawValue: eventRaw) else {
                return .error("Unknown hook event: \(eventRaw)")
            }
            do {
                let command = try CommandParser.parse(source)
                let id = hookRegistry.bind(event: event, command: command, conditionFormat: condition)
                return .hookID(id)
            } catch {
                return .error("Parse failed: \(error)")
            }
        case let .unbindHook(id):
            return hookRegistry.unbind(id: id) ? .ok : .error("Hook not found")
        case let .listHooks(eventRaw):
            let event = eventRaw.flatMap(HookEvent.init(rawValue:))
            let entries = hookRegistry.list(event: event).map {
                HookEntry(id: $0.id, event: $0.event.rawValue, commandSource: $0.command.shortDescription, condition: $0.conditionFormat)
            }
            return .hooks(entries)
        case .showMessages:
            messageLogLock.lock(); defer { messageLogLock.unlock() }
            return .text(messageLog.joined(separator: "\n"))
        case .flushSessionState:
            // Synchronous write, bypassing the normal debounce — see the request's own doc
            // comment. Runs under the registry lock like every other case here, so it can't
            // race a concurrent layout mutation into `editor.snapshot`.
            applyAgentChangesLocked(agentScan())
            retryUnresolvedSessionIDsLocked()
            try? store.saveImmediately(editor.snapshot)
            return .ok
        case let .displayMessage(format):
            // Render via FormatString using whatever context the daemon can
            // build right now (active workspace/tab from snapshot). UI clients
            // observe the notification bus and decide how to surface it.
            postDisplayMessage(FormatString.evaluate(format, context: buildFormatContext()))
            return .ok
        case .runGit, .browserOpen, .browserNavigate, .browserWait, .browserSnapshot, .browserInteract, .browserClose, .browserScreenshot, .browserNetwork, .browserCookies, .browserStorage, .browserEvaluate, .browserGoBack, .browserGoForward, .browserReload, .browserResponse:
            return .error("Browser/Git requests are handled at the daemon server layer")
        }
    }

    /// ISO8601DateFormatter is documented thread-safe; one instance instead of a
    /// per-message allocation while serializing the message lock.
    nonisolated(unsafe) private static let messageTimestamp = ISO8601DateFormatter()

    /// Post an already-rendered display-message line: append to the `show-messages`
    /// log and notify UI clients. Split from the IPC handler so hook-fired
    /// display-message can render with the HOOK's context (the event's subject —
    /// e.g. the closed session) instead of the active chain — which also means
    /// hook-fired messages land in `show-messages` like client-sent ones.
    func postDisplayMessage(_ text: String) {
        messageLogLock.lock()
        messageLog.append("[\(Self.messageTimestamp.string(from: Date()))] \(text)")
        if messageLog.count > Self.messageLogCap { messageLog.removeFirst(messageLog.count - Self.messageLogCap) }
        messageLogLock.unlock()
        NotificationBus.shared.post(AgentNotification(
            surfaceID: nil,
            daemonSurfaceID: nil,
            title: "Kouen",
            body: text
        ))
    }

    private func subscribe(surfaceID: String) -> IPCResponse {
        // Real streaming lives on the daemon socket layer (DaemonServer); here
        // we just acknowledge so callers don't crash.
        return .ok
    }

    public func subscribe(
        surfaceID: String,
        handler: @escaping @Sendable (Data, UInt64) -> Void
    ) -> UUID? {
        lock.lock()
        let session = sessions[surfaceID]
        lock.unlock()
        return session?.subscribe(handler)
    }

    public func cancelSubscription(surfaceID: String, token: UUID) {
        lock.lock()
        let session = sessions[surfaceID]
        lock.unlock()
        session?.cancelSubscription(token: token)
    }

    public func applyAgentChanges(_ changes: [String: AgentDetector.AgentDetection]) {
        lock.lock()
        defer { lock.unlock() }
        applyAgentChangesLocked(changes)
    }

    private func currentCwdLocked(forSurfaceKey surfaceKey: String) -> String {
        sessions[surfaceKey]?.currentWorkingDirectory()
            ?? editor.tab(forSurfaceKey: surfaceKey).flatMap { m in
                editor.snapshot.workspaces.first(where: { $0.id == m.workspaceID })?
                    .sessions.flatMap { $0.tabs }
                    .first(where: { $0.id == m.tabID })?.cwd
            }
            ?? ""
    }

    /// Update (or create) the persisted recovery record for a live agent. Returns true if changed.
    private func updateRecoveryForLiveAgentLocked(surfaceKey: String, snapshot: AgentSnapshot) {
        let cwd = currentCwdLocked(forSurfaceKey: surfaceKey)
        var info = editor.surfaceRecovery(forSurfaceKey: surfaceKey) ?? PaneRecoveryInfo(
            agentKind: snapshot.kind,
            cwd: cwd,
            preCrashActivity: snapshot.activity
        )
        let previousState = info.state
        let previousKind = info.agentKind
        let previousPID = info.agentPIDAtSave
        info.agentKind = snapshot.kind
        if previousKind != snapshot.kind {
            info.agentSessionID = nil
        }
        if !cwd.isEmpty { info.cwd = cwd }
        if snapshot.pid > 0, let arguments = agentArguments(snapshot.pid) {
            info.relaunchCommand = AgentRelaunchCommand.build(kind: snapshot.kind, arguments: arguments)
        }
        if snapshot.kind == .claudeCode, info.relaunchCommand != nil {
            // `claude rc` is a server: any saved ID belongs to a session that ran here before it.
            info.agentSessionID = nil
        } else if let resolvedID = sessionIDResolver(snapshot.kind, snapshot.pid, cwd) {
            let trimmedID = resolvedID.trimmingCharacters(in: .whitespacesAndNewlines)
            let existing = info.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // RC-4: an idle pane already bound to the same live process keeps its session ID —
            // a heuristic resolver hit (e.g. a sibling conversation in the same cwd) must not overwrite it.
            let sameLiveProcess = previousKind == snapshot.kind && (previousPID == nil || snapshot.pid <= 0 || previousPID == snapshot.pid)
            let keepExisting = sameLiveProcess && !existing.isEmpty && existing != trimmedID && snapshot.activity == .idle
            if !trimmedID.isEmpty, !keepExisting {
                info.agentSessionID = trimmedID
                // The agent is live with its session again, so the last resume worked:
                // only consecutive failed resumes may count toward maxAutoAttempts.
                info.attemptCount = 0
                clearDuplicateSessionIDLocked(trimmedID, keepingSurfaceKey: surfaceKey)
            }
        }
        info.preCrashActivity = snapshot.activity
        info.lastUpdatedAt = Date()
        info.wasAgentActive = true
        info.failureReason = nil
        if snapshot.pid > 0 { info.agentPIDAtSave = snapshot.pid }
        if let shellPID = sessions[surfaceKey]?.currentChildPID, shellPID > 0 { info.shellPIDAtSave = Int32(shellPID) }
        // A live agent clears any recovery banner; a verified resume is `.recovered`.
        if previousState == .resuming {
            info.state = .recovered
            info.attemptCount = 0
        } else {
            info.state = .exited
        }
        editor.setSurfaceRecovery(info, forSurfaceKey: surfaceKey)
    }

    func applyAgentChangesLocked(_ changes: [String: AgentDetector.AgentDetection]) {
        // Fire agent-state-changed only on an actual activity transition, so a steady
        // "working" stream of scans doesn't spam the hook.
        var transitioned: [String] = []
        for (surfaceKey, detection) in changes {
            let snapshot = detection.primary
            let before = agentActivityString(forSurfaceKey: surfaceKey)
            editor.setAgent(snapshot, forSurfaceKey: surfaceKey)
            editor.setSubagents(detection.subagents, forSurfaceKey: surfaceKey)
            if let snapshot {
                for (id, run) in activeAutomationRuns where run.surfaceID == surfaceKey {
                    activeAutomationRuns[id]?.sawAgent = true
                }
                updateRecoveryForLiveAgentLocked(surfaceKey: surfaceKey, snapshot: snapshot)
            } else if !isShuttingDown, sessions[surfaceKey] != nil,
                      var info = editor.surfaceRecovery(forSurfaceKey: surfaceKey),
                      info.state != .resuming, info.wasAgentActive,
                      info.state == .exited || info.state == .recovered {
                // RC-6: the agent went away while its shell is still alive — the user exited
                // it. Never auto-resume it on the next restart.
                info.wasAgentActive = false
                info.state = .exited
                info.lastUpdatedAt = Date()
                editor.setSurfaceRecovery(info, forSurfaceKey: surfaceKey)
            }
            if before != snapshot?.activity.rawValue { transitioned.append(surfaceKey) }
            // Phase 5: An agent that transitioned to .awaiting is waiting on the user
            if snapshot?.activity == .awaiting {
                markWaiting(surfaceKey: surfaceKey, text: "Waiting for user input")
            }
            // An agent that resumed producing output is no longer "waiting on the user" —
            // clear a stale `waiting` status (left by a notify/stop hook) on the transition
            // into working. Without this, a tab once marked waiting suppressed the working
            // indicator for the whole next turn.
            if snapshot?.activity == .working, before != AgentActivity.working.rawValue {
                _ = clearWaitingStatusLocked(surfaceKey: surfaceKey)
            }
        }
        commit(immediate: false)
        for surfaceKey in transitioned { fireHookLocked(.agentStateChanged, surfaceKey: surfaceKey) }
    }

    /// RC-2: re-resolve the session ID for live agents whose record still lacks one, even when the
    /// detector reports no change (the CLI may write its session file after first detection).
    public func retryUnresolvedSessionIDs() {
        lock.lock()
        defer { lock.unlock() }
        retryUnresolvedSessionIDsLocked()
    }

    func retryUnresolvedSessionIDsLocked() {
        var changed = false
        for tab in editor.snapshot.workspaces.flatMap({ $0.sessions.flatMap(\.tabs) }) {
            for surfaceID in tab.rootPane.allSurfaceIDs() {
                let key = surfaceID.uuidString
                guard sessions[key] != nil, let snapshot = AgentDetector.snapshot(forSurfaceKey: key) else { continue }
                let sid = editor.surfaceRecovery(forSurfaceKey: key)?.agentSessionID?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard sid.isEmpty else { continue }
                updateRecoveryForLiveAgentLocked(surfaceKey: key, snapshot: snapshot)
                changed = true
            }
        }
        if changed { commit(immediate: false) }
    }

    /// Orderly shutdown, step 1: final agent scan + SID resolution, then a synchronous save, then
    /// freeze recovery metadata so PTY teardown cannot rewrite it.
    public func prepareForShutdown() {
        lock.lock()
        defer { lock.unlock() }
        guard !isShuttingDown else { return }
        applyAgentChangesLocked(agentScan())
        retryUnresolvedSessionIDsLocked()
        try? store.saveImmediately(editor.snapshot)
        isShuttingDown = true
    }

    /// Orderly shutdown, step 2 (RC-1): close every PTY (which snapshots and terminates its full
    /// descendant process tree with `SIGTERM` → `SIGKILL` escalation) and SIGHUP the foreground
    /// process group so shells/agents/MCP/external-browser children do not leak across restarts.
    public func terminateAllSurfacesForShutdown() {
        ProjectConfig.terminateAllSetupScripts()
        lock.lock()
        isShuttingDown = true
        let all = Array(sessions.values)
        lock.unlock()
        for pty in all {
            let pid = pty.currentChildPID
            // Close first so RealPty snapshots the full ppid tree before SIGHUP reparents children.
            pty.close()
            if pid > 1 { _ = kill(-pid, SIGHUP) }
        }
    }

    /// True if any tab currently has a detected primary agent — drives `AgentScanner`'s
    /// adaptive scan cadence (P38 Phase B).
    public func hasAnyPrimaryAgent() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return editor.snapshot.workspaces.contains {
            $0.sessions.contains { $0.tabs.contains { $0.agent != nil } }
        }
    }

    /// True if any tab is currently running an active command or agent (dev server candidate).
    public func hasAnyActiveSubprocessOrAgent() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        for workspace in editor.snapshot.workspaces {
            for session in workspace.sessions {
                for tab in session.tabs {
                    if tab.agent != nil { return true }
                    if let cmd = tab.currentCommand, !["zsh", "bash", "fish", "sh"].contains(cmd) {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// Clear a surface's accumulated trailing-output buffer under `monitorLock` — shared by the
    /// mark-waiting and clear-waiting transitions so neither leaves stale prompt text sitting in
    /// the tail for the other to re-match against.
    private func resetTrailingOutputLocked(surfaceKey: String) {
        monitorLock.lock()
        monitors[surfaceKey]?.trailingOutput = Data()
        monitorLock.unlock()
    }

    private func reviewFeedbackAgentLocked(_ surfaceID: String) -> (RealPty, AgentSnapshot, Bool)? {
        guard let pty = sessions[surfaceID], let match = editor.tab(forSurfaceKey: surfaceID),
              let tab = editor.snapshot.workspaces.first(where: { $0.id == match.workspaceID })?
                .sessions.flatMap(\.tabs).first(where: { $0.id == match.tabID }),
              let agent = tab.paneAgents?[surfaceID] else { return nil }
        return (pty, agent, agent.activity == .idle && tab.status != .waiting)
    }

    private func sendReviewFeedback(_ request: ReviewFeedbackRequest) -> IPCResponse {
        let target = request.target
        acquireRegistryLock()
        if reviewFeedbackAttempts.contains(request.attemptID) {
            lock.unlock()
            return .reviewFeedbackDelivery(.pasted)
        }
        let initial = reviewFeedbackAgentLocked(target.surfaceID)
        lock.unlock()

        guard let data = ReviewFeedbackText.paste(request.text) else { return .reviewFeedbackDelivery(.invalidPayload) }
        guard let (pty, agent, idle) = initial, pty.reviewTarget(for: agent) == target else {
            return .reviewFeedbackDelivery(.targetChanged)
        }
        guard idle else { return .reviewFeedbackDelivery(.notIdle) }
        guard let directory = pty.reviewAgentDirectory(agent.pid) else {
            return .reviewFeedbackDelivery(.worktreeChanged)
        }
        let binding = ReviewWorktree.binding(at: directory)
        let pasteSequence = pty.reviewPasteSequence()

        acquireRegistryLock()
        defer { lock.unlock() }
        if reviewFeedbackAttempts.contains(request.attemptID) { return .reviewFeedbackDelivery(.pasted) }
        guard !reviewFeedbackAttempts.isFull else { return .reviewFeedbackDelivery(.attemptLimit) }
        guard let (live, liveAgent, liveIdle) = reviewFeedbackAgentLocked(target.surfaceID),
              live === pty, live.reviewAgentDirectory(liveAgent.pid) == directory else {
            return .reviewFeedbackDelivery(.targetChanged)
        }
        if let rejection = ReviewFeedbackAttempts.rejection(expected: request, actualTarget: live.reviewTarget(for: liveAgent),
                                                            actualWorktree: binding, idle: liveIdle) {
            return .reviewFeedbackDelivery(rejection)
        }
        guard let pasteSequence, live.reviewOutputSequence == pasteSequence else {
            return .reviewFeedbackDelivery(.pasteModeUnavailable)
        }
        guard checkWriteOriginLocked(surfaceID: target.surfaceID, origin: .human) == nil else {
            return .reviewFeedbackDelivery(.writeDenied)
        }
        live.enqueueWrite(data, reviewTarget: target, agentDirectory: directory, outputSequence: pasteSequence)
        reviewFeedbackAttempts.acknowledge(request.attemptID)
        return .reviewFeedbackDelivery(.pasted)
    }

    /// Record a human write's timestamp, or reject an automation write that lands within
    /// `humanWriteLockWindow` of the surface's last one. Returns the rejection response to
    /// short-circuit `handle(_:)` with, or nil to proceed with the write. Caller holds `lock`.
    private func checkWriteOriginLocked(surfaceID: String, origin: WriteOrigin) -> IPCResponse? {
        switch origin {
        case .human:
            monitorLock.lock()
            lastHumanWriteAt[surfaceID] = Date()
            monitorLock.unlock()
            return nil
        case .automation:
            monitorLock.lock()
            let last = lastHumanWriteAt[surfaceID]
            monitorLock.unlock()
            if let last, Date().timeIntervalSince(last) < Self.humanWriteLockWindow {
                return .error("locked: human active on this surface")
            }
            // Main Branch & Dirty Tree Guard (P46 Phase 3): an automation write landing on a tab
            // that's sitting directly on a protected branch (no worktree isolation) is exactly
            // the case `WorktreeAutoIsolateService` isolates branch *switches* away from — this
            // catches the tab that was already there (e.g. the very first turn, before any
            // switch fired) or one the human deliberately reused. Caller (`handle(_:)`) already
            // holds `lock`, so reading `editor` here is safe.
            guard let match = editor.tab(forSurfaceKey: surfaceID),
                  let tab = editor.snapshot.workspaces.first(where: { $0.id == match.workspaceID })?
                      .sessions.flatMap(\.tabs).first(where: { $0.id == match.tabID }),
                  tab.worktreePath == nil // isolated tabs are exempt from both checks below
            else { return nil }

            if let branch = tab.gitBranch, WorktreeManager.protectedBranches.contains(branch) {
                return .error("locked: automation write refused — this tab is on protected branch '\(branch)' with no worktree isolation")
            }
            // Dirty Tree half: even on a non-protected branch, writing into an unisolated
            // checkout that already has uncommitted changes risks clobbering work the human
            // (or another session) has in progress there. Cached (2s TTL) — this check runs on
            // every automation write, and shelling out to `git status` per write would be a real
            // latency/CPU cost on an automation-heavy session.
            if isDirtyCached(cwd: tab.cwd) {
                return .error("locked: automation write refused — '\(tab.cwd)' has uncommitted changes with no worktree isolation")
            }
            return nil
        }
    }

    /// `WorktreeManager.isDirty`, cached per cwd for `dirtyCheckTTL` — `monitorLock`-guarded
    /// alongside the other small per-surface/per-path caches this file already keeps.
    private static let dirtyCheckTTL: TimeInterval = 2
    private func warmDirtyCacheIfNeeded(for request: IPCRequest) {
        let surfaceID: String
        let origin: WriteOrigin
        switch request {
        case let .send(id, _, o), let .sendData(id, _, o), let .sendKeys(id, _, o):
            surfaceID = id
            origin = o
        default:
            return
        }
        guard origin == .automation else { return }

        acquireRegistryLock()
        let cwdToCheck: String?
        if let match = editor.tab(forSurfaceKey: surfaceID),
           let tab = editor.snapshot.workspaces.first(where: { $0.id == match.workspaceID })?
               .sessions.flatMap(\.tabs).first(where: { $0.id == match.tabID }),
           tab.worktreePath == nil,
           !(tab.gitBranch.map { WorktreeManager.protectedBranches.contains($0) } ?? false) {
            monitorLock.lock()
            let cached = dirtyTreeCache[tab.cwd]
            monitorLock.unlock()
            cwdToCheck = cached == nil ? tab.cwd : nil
        } else {
            cwdToCheck = nil
        }
        lock.unlock()

        if let cwdToCheck {
            let dirty = computeDirtyTree(cwdToCheck)
            recordDirtyCheckResult(cwd: cwdToCheck, dirty: dirty)
        }
    }

    private func isDirtyCached(cwd: String) -> Bool {
        monitorLock.lock()
        if let cached = dirtyTreeCache[cwd] {
            if Date().timeIntervalSince(cached.checkedAt) >= Self.dirtyCheckTTL {
                triggerDirtyCheckBackgroundLocked(cwd: cwd)
            }
            monitorLock.unlock()
            return cached.dirty
        }
        // Unexpected cold miss while registry lock is held: never run synchronous git under lock.
        triggerDirtyCheckBackgroundLocked(cwd: cwd)
        monitorLock.unlock()
        return false
    }

    private func triggerDirtyCheckBackgroundLocked(cwd: String) {
        if dirtyCheckInProgress.insert(cwd).inserted {
            let compute = computeDirtyTree
            Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                let dirty = compute(cwd)
                self.recordDirtyCheckResult(cwd: cwd, dirty: dirty)
            }
        }
    }

    private func recordDirtyCheckResult(cwd: String, dirty: Bool) {
        monitorLock.lock()
        defer { monitorLock.unlock() }
        dirtyTreeCache[cwd] = (dirty, Date())
        dirtyCheckInProgress.remove(cwd)
    }

    /// Reset a `waiting` tab back to idle (clearing its notification text). No-op — and no
    /// revision bump — when the tab isn't waiting. Caller must hold `lock`.
    @discardableResult
    private func clearWaitingStatusLocked(surfaceKey: String) -> Bool {
        resetTrailingOutputLocked(surfaceKey: surfaceKey)
        guard let surfaceID = SurfaceID(uuidString: surfaceKey),
              let match = editor.tab(forSurfaceKey: surfaceKey),
              editor.snapshot.workspaces
                  .first(where: { $0.id == match.workspaceID })?
                  .sessions.flatMap(\.tabs)
                  .first(where: { $0.id == match.tabID })?.status == .waiting
        else { return false }
        editor.clearTabNotification(surfaceID: surfaceID)
        return true
    }

    /// Current agent activity (raw) for the tab backing `surfaceKey`, or nil. Caller
    /// must hold `lock`.
    private func agentActivityString(forSurfaceKey surfaceKey: String) -> String? {
        guard let match = editor.tab(forSurfaceKey: surfaceKey) else { return nil }
        return editor.snapshot.workspaces
            .first(where: { $0.id == match.workspaceID })?
            .sessions.flatMap { $0.tabs }
            .first(where: { $0.id == match.tabID })?
            .agent?.activity.rawValue
    }

    /// Per-pane agent activity for `surfaceKey`, isolated from sibling panes in the same tab.
    /// Caller must hold `lock`.
    private func paneAgentActivityLocked(forSurfaceKey surfaceKey: String) -> AgentActivity? {
        guard let match = editor.tab(forSurfaceKey: surfaceKey) else { return nil }
        return editor.snapshot.workspaces
            .first(where: { $0.id == match.workspaceID })?
            .sessions.flatMap { $0.tabs }
            .first(where: { $0.id == match.tabID })?
            .paneAgents?[surfaceKey]?.activity
    }

    func setSurfaceCommandForTesting(_ command: String, surfaceID: String) {
        lock.lock()
        surfaceCommands[surfaceID] = command
        lock.unlock()
    }

    func hasSurfaceCommandForTesting(_ surfaceID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return surfaceCommands[surfaceID] != nil
    }

    func isAutomationPromptDelivered(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeAutomationRuns[id]?.promptDelivered ?? false
    }

    private func recordAutomationPromptResult(automationID: UUID, surfaceID: String, response: IPCResponse) {
        if case let .error(message) = response {
            automationStore.recordRun(id: automationID, status: "error: \(message)")
            lock.lock()
            if activeAutomationRuns[automationID]?.surfaceID == surfaceID {
                activeAutomationRuns.removeValue(forKey: automationID)
            }
            lock.unlock()
            return
        }
        lock.lock()
        if activeAutomationRuns[automationID]?.surfaceID == surfaceID {
            activeAutomationRuns[automationID]?.promptDelivered = true
            activeAutomationRuns[automationID]?.promptDeliveredAt = clock()
        }
        lock.unlock()
    }

    public func refreshSurfaceMetadata() {
        // `currentWorkingDirectory()` runs `ProcessScan.livePIDs()` (a `proc_listpids` of EVERY
        // system PID) per surface — measured 6.2ms@10 panes / 11.7ms@20 — and was previously
        // computed while holding `lock`, blocking ALL IPC (keystroke `sendData`, snapshots) for
        // that whole window every ~1.5s. Mirror the `surfaceTelemetry` pattern: snapshot strong
        // refs under the lock, compute each cwd OFF the lock, then re-acquire to commit — and
        // re-validate identity + the current cwd under the lock before each write.
        lock.lock()
        let snap = Array(sessions)  // [(key, RealPty)] — strong refs keep PTYs alive off-lock
        lock.unlock()

        // Off-lock: walk every surface's process tree without contending with IPC. Keep the
        // exact `session` instance alongside its probed cwd so the re-acquire below can confirm
        // the surface wasn't closed/replaced before committing (PID reuse safety). Capture the PID
        // the cwd was computed for so a respawn during the probe (same RealPty, new child) can't
        // commit the OLD child's cwd for the NEW one.
        let probed: [(key: String, session: RealPty, uuid: UUID, pid: pid_t, cwd: String, command: String?)] = snap.compactMap { key, session in
            guard let uuid = UUID(uuidString: key), let result = session.probeWorkingDirectory() else {
                return nil
            }
            // Foreground command rides the same probe cycle (one extra ioctl + name lookup).
            // Guarded by the same child PID so a respawn can't commit the old child's command.
            let command = session.probeForegroundCommand()
            return (key, session, uuid, result.pid, result.cwd, command?.pid == result.pid ? command?.command : nil)
        }
        guard !probed.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        var changed = false
        for entry in probed {
            // The surface could have been closed/replaced while we were off-lock — only commit if
            // the exact instance we probed is still registered under this key, AND its child PID is
            // still the one we probed. A respawn swaps childPID on the same RealPty instance, so the
            // `===` check alone would commit a stale cwd; skip and let the next ~1.5s cycle re-probe.
            guard sessions[entry.key] === entry.session,
                  entry.session.currentChildPID == entry.pid,
                  let match = editor.tab(for: entry.uuid)
            else { continue }
            // Re-read the tab's stored cwd under the lock; the proc-scan result (`entry.cwd`) was
            // computed off-lock so we never re-run that O(all-PIDs) walk while holding the lock.
            let tab = editor.snapshot.workspaces
                .first(where: { $0.id == match.workspaceID })?
                .sessions
                .flatMap { $0.tabs }
                .first(where: { $0.id == match.tabID })
            if tab?.cwd != entry.cwd {
                editor.updateTabCwd(surfaceID: entry.uuid, path: entry.cwd)
                changed = true
            }
            if let command = entry.command {
                if surfaceCommands[entry.key] != command {
                    surfaceCommands[entry.key] = command
                }
                if tab?.currentCommand != command {
                    editor.updateTabCurrentCommand(surfaceID: entry.uuid, command: command)
                    changed = true
                }
            } else {
                surfaceCommands.removeValue(forKey: entry.key)
            }
        }
        if editor.clearStaleWorktreeTags() { changed = true }
        if changed { commit(immediate: false) }
    }

    /// TCP-listening-port refresh (P39 G1): one batched `lsof` across every surface's process
    /// tree, mirroring `refreshSurfaceMetadata`'s off-lock probe / re-validate-then-commit shape
    /// so a slow `lsof` fork never blocks IPC (`sendData`, snapshots) the way holding `lock`
    /// during the probe would.
    public func refreshListeningPorts() {
        lock.lock()
        let snap = Array(sessions)
        lock.unlock()

        var roots: [String: Int32] = [:]
        var probedPID: [String: pid_t] = [:]
        roots.reserveCapacity(snap.count)
        for (key, session) in snap {
            let pid = session.currentChildPID
            roots[key] = pid
            probedPID[key] = pid
        }
        guard !roots.isEmpty else { return }

        // Off-lock: forks `lsof`, so this must never run while `lock` is held.
        let portsByKey = ListeningPortScanner.scan(roots: roots)

        lock.lock()
        defer { lock.unlock() }
        var changed = false
        for (key, session) in snap {
            // Re-validate identity + child PID before committing — the probed root PID may
            // belong to an already-respawned child by the time `lsof` returns.
            guard sessions[key] === session,
                  session.currentChildPID == probedPID[key],
                  let uuid = UUID(uuidString: key),
                  let match = editor.tab(for: uuid)
            else { continue }
            let tab = editor.snapshot.workspaces
                .first(where: { $0.id == match.workspaceID })?
                .sessions.flatMap { $0.tabs }
                .first(where: { $0.id == match.tabID })
            let ports = portsByKey[key] ?? []
            if tab?.listeningPorts != ports {
                editor.updateTabListeningPorts(surfaceID: uuid, ports: ports)
                changed = true
            }
        }
        if changed { commit(immediate: false) }
    }

    /// Lightweight CWD-only refresh: reads each surface's direct shell PID cwd via a single
    /// `proc_pidinfo` syscall (no process-tree walk). O(N) where N = open surfaces, ~0.1ms
    /// total. Suitable for 500ms polling without significant CPU cost.
    /// A shell's cwd only changes alongside output (the prompt redraw), so a surface that has been
    /// silent for a while needs no 0.5s probe; the 1.5s metadata scan still covers stragglers.
    static func shouldProbeCwd(idleSeconds: TimeInterval?) -> Bool {
        guard let idleSeconds else { return true }
        return idleSeconds < 3
    }

    public func refreshCwdOnly() {
        lock.lock()
        let snap = Array(sessions)
        lock.unlock()

        let probed: [(key: String, session: RealPty, uuid: UUID, pid: pid_t, cwd: String)] = snap.compactMap { key, session in
            // Skip surfaces where a subprocess holds the foreground; the 1.5s metadata
            // scan (refreshSurfaceMetadata) covers those. Both paths report the shell's
            // own cwd — never a descendant's — so a session stays pinned to its worktree
            // even while a build/agent subprocess runs in another directory.
            guard Self.shouldProbeCwd(idleSeconds: surfaceIdleTime(for: key)),
                  session.isShellInForeground(),
                  let uuid = UUID(uuidString: key), let result = session.probeShellCwd() else { return nil }
            return (key, session, uuid, result.pid, result.cwd)
        }
        guard !probed.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        var changed = false
        for entry in probed {
            guard sessions[entry.key] === entry.session,
                  entry.session.currentChildPID == entry.pid,
                  let match = editor.tab(for: entry.uuid)
            else { continue }
            let tab = editor.snapshot.workspaces
                .first(where: { $0.id == match.workspaceID })?
                .sessions.flatMap { $0.tabs }
                .first(where: { $0.id == match.tabID })
            if tab?.cwd != entry.cwd {
                editor.updateTabCwd(surfaceID: entry.uuid, path: entry.cwd)
                changed = true
            }
        }
        if changed { commit(immediate: false) }
    }

    /// Count of identified clients, injected by `DaemonServer` (which owns the FDs) for
    /// `#{session_attached}`. Must be safe to call under `lock` from any thread — the
    /// server backs it with its own counter, never a hop onto the daemon queue.
    public var attachedClientCountProvider: (@Sendable () -> Int)?

    /// Build a `FormatContext` from the current snapshot's active selection.
    /// Used by `display-message` and hook firing. Conservative: nil fields
    /// stay nil so format strings render an empty token instead of "(none)".
    public func buildFormatContext(surfaceKey: String? = nil, clientName: String? = nil) -> FormatContext {
        FormatContextBuilder.build(
            snapshot: editor.snapshot,
            editor: editor,
            surfaceKey: surfaceKey,
            clientName: clientName,
            sessions: sessions,
            attachedClientCount: attachedClientCountProvider?()
        )
    }

    // MARK: - Hook firing

    /// Schedule the hooks bound to `event`. MUST be called with `lock` held: it reads
    /// the locked snapshot to build the context, then fires on `hookQueue` so the
    /// commands run after the current mutation commits and the lock is released.
    /// `context` overrides the snapshot-derived one for events whose subject is gone
    /// by fire time (session-closed captures its context before the mutation).
    private func fireHookLocked(_ event: HookEvent, surfaceKey: String? = nil, context: FormatContext? = nil) {
        let resolved = context ?? buildFormatContext(surfaceKey: surfaceKey)
        hookExecutionHelper.fire(event, context: resolved)
    }

    /// Client attach/detach originate in `DaemonServer` (which owns FDs), outside the
    /// registry lock — these acquire the lock to build a consistent context.
    public func fireClientAttached(label: String?) {
        lock.lock(); let context = buildFormatContext(clientName: label); lock.unlock()
        hookExecutionHelper.fire(.clientAttached, context: context)
    }

    public func fireClientDetached(label: String?) {
        lock.lock(); let context = buildFormatContext(clientName: label); lock.unlock()
        hookExecutionHelper.fire(.clientDetached, context: context)
        // `destroy-unattached`: when the last client detaches, kill sessions that have no
        // attached clients if the option is on.
        enforceDestroyUnattached()
    }

    private func enforceDestroyUnattached() {
        lock.lock()
        let enabled = optionStore.get("destroy-unattached")?.boolValue ?? false
        guard enabled else { lock.unlock(); return }
        let attachedCount = attachedClientCountProvider?() ?? 1
        guard attachedCount == 0 else { lock.unlock(); return }
        // Kill every session's surfaces to release PTYs. The editor snapshot will
        // reflect an empty workspace on the next client connect.
        let surfaceIDs = Array(sessions.keys)
        lock.unlock()
        for sid in surfaceIDs {
            lock.lock(); let session = sessions[sid]; lock.unlock()
            session?.close()
        }
    }

    // MARK: - Hook target resolution + shell execution

    /// Active-selection resolvers used by `DaemonCommandExecutor` for target-less hook
    /// commands. Best-effort first-leaf until Phase 2 adds a server-side active pane.
    func activeWorkspaceID() -> WorkspaceID? {
        lock.lock(); defer { lock.unlock() }
        return editor.snapshot.activeWorkspaceID
    }

    func activeTabID() -> TabID? {
        lock.lock(); defer { lock.unlock() }
        return editor.snapshot.activeWorkspace?.activeTab?.id
    }

    func activePaneID() -> PaneID? {
        lock.lock(); defer { lock.unlock() }
        return editor.snapshot.activeWorkspace?.activeTab?.rootPane.allPaneIDs().first
    }

    func activePaneSurfaceKey() -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let pane = editor.snapshot.activeWorkspace?.activeTab?.rootPane.allPaneIDs().first else { return nil }
        return editor.surfaceID(forPaneID: pane)?.uuidString
    }

    /// Run `command` via `/bin/sh -c` for a `run-shell` hook. Async (fire-and-forget);
    /// when `captureToBuffer` is set, stdout is stored in a paste buffer on completion.
    func runShellForHook(_ command: String, captureToBuffer: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let pipe = captureToBuffer ? Pipe() : nil
        let terminated = DispatchSemaphore(value: 0)
        if let pipe {
            process.standardOutput = pipe
            process.terminationHandler = { _ in terminated.signal() }
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            try? pipe?.fileHandleForReading.close()
            try? pipe?.fileHandleForWriting.close()
            fputs("KouenDaemon: run-shell hook failed: \(error)\n", kouenStderr)
            return
        }

        // Foundation reaps the fire-and-forget child even when there is no capture.
        guard let pipe else { return }
        try? pipe.fileHandleForWriting.close()
        DispatchQueue.global().async { [weak self] in
            var data = Data()
            DaemonPipeReader.drain(pipe.fileHandleForReading, from: process) { data.append($0) }
            terminated.wait()
            if !data.isEmpty {
                _ = self?.handle(.setBuffer(name: nil, data: data))
            }
        }
    }

    /// Run `command` via `/bin/sh -c` synchronously and report exit-0 for `if-shell`.
    /// Called on `hookQueue`, never under the registry lock.
    func evaluateShellCondition(_ command: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    public func runGitCommandInDaemon(args: [String], cwd: String) async -> (output: String, stderr: String, success: Bool) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = GitCommitCommand.run(args, in: cwd)
                continuation.resume(returning: (result.stdout, result.stderr, result.isSuccess))
            }
        }
    }

    /// Fired with a surface's key whenever its tab reaches `.waiting` or `.done` — lets
    /// `DaemonServer` wake any `kouen agent wait` blocked on that surface's channel instead of
    /// it busy-polling (P46 Pillar 6 gap 4).
    /// May fire from a different queue than the caller's own (`processMonitors` runs on
    /// `hookQueue`, `.notify`/`.notifyDone` run on `DaemonServer`'s `queue`) — the receiver must
    /// hop to whatever queue it needs, not assume one.
    public var onAgentStatusReachedTerminal: (@Sendable (String) -> Void)?

    private func markWaiting(surfaceKey: String, text: String) {
        guard let match = editor.tab(forSurfaceKey: surfaceKey) else { return }
        editor.setTabStatus(
            workspaceID: match.workspaceID,
            tabID: match.tabID,
            status: .waiting,
            notificationText: text
        )
        onAgentStatusReachedTerminal?(surfaceKey)
    }

    /// Stop-hook completion: the tab isn't blocking on the user, so `.done` (not `.waiting`) —
    /// the Agent Notch only shows Reply/Deny/Allow controls for `.waiting`.
    private func markDone(surfaceKey: String, text: String) {
        guard let match = editor.tab(forSurfaceKey: surfaceKey) else { return }
        editor.setTabStatus(
            workspaceID: match.workspaceID,
            tabID: match.tabID,
            status: .done,
            notificationText: text
        )
        onAgentStatusReachedTerminal?(surfaceKey)
    }

    /// P46 Phase 4: Tier 1 verification failed after this turn — reuses `TabStatus.error`
    /// (defined since the type's introduction, never actually set anywhere until now). Runs off
    /// the registry lock (called from the same `hookQueue.async` checkpoint block `.notifyDone`
    /// schedules), so — unlike `markWaiting`/`markDone`, which assume the caller already holds
    /// `lock` — this acquires it itself.
    private func markVerificationFailed(surfaceKey: String, summary: String) {
        acquireRegistryLock()
        defer { lock.unlock() }
        guard let match = editor.tab(forSurfaceKey: surfaceKey) else { return }
        editor.setTabStatus(
            workspaceID: match.workspaceID,
            tabID: match.tabID,
            status: .error,
            notificationText: summary
        )
        commit(immediate: false)
        onAgentStatusReachedTerminal?(surfaceKey)
    }

    /// Structural changes save synchronously; the per-command metadata refreshes pass `false` to
    /// ride the store's 0.5s debounce instead of a full JSON write under the lock each prompt.
    private func commit(immediate: Bool = true) {
        let revision = editor.snapshot.revision
        if immediate {
            do {
                try store.saveImmediately(editor.snapshot)
            } catch {
                fputs("KouenDaemon snapshot save failed: \(error)\n", kouenStderr)
            }
        } else {
            store.save(editor.snapshot)
        }
        NotificationBus.shared.postSnapshotChanged(revision: revision)
        onSnapshotCommitted?(revision)
    }

    /// `freshlyCreated` marks a surface the user just asked for (new tab/session/split/
    /// `createSurface`) as opposed to a boot restore or reattach revival — only a fresh
    /// surface may consume the pending first-run / what's-new banner.
    private func createOrEnsureSurface(
        surfaceID: String,
        cwd: String?,
        shell: String?,
        rows: UInt16,
        cols: UInt16,
        scrollbackBytes: Int?,
        freshlyCreated: Bool = false
    ) -> String? {
        if sessions[surfaceID] != nil {
            // Existing surface: do NOT resize here. A surface's geometry is owned by the
            // per-client resize votes (`resizeSurface`), which every client sends once its
            // view (GUI) or TTY (CLI attach) lays out. `ensureSurface` carries only a
            // placeholder 24×80 — resizing a live PTY to that on every reattach (e.g. an app
            // relaunch that re-grabs daemon-kept surfaces) storms SIGWINCH: the shell redraws
            // its prompt at 80 cols, that redraw overlaps the replayed scrollback (captured at
            // the real width) and the real resize that immediately follows, leaving the garbled
            // overlapping prompt seen on terminal restart. Returning early keeps the surface at
            // its real size until the client's own resize vote arrives.
            return surfaceID
        }
        do {
            let shellPath = Self.resolveShell(shellCandidate(for: shell))
            let workDir = existingWorkingDirectory(cwd)
            // Terminal identity advertised to the child shell (TERM_PROGRAM). Single source: the
            // `terminal-identity` option the GUI/CLI sets; the app reads the same value for its
            // XTVERSION reply.
            let identity = TerminalIdentity.spec(forOption: optionStore.get(TerminalIdentity.optionKey)?.stringValue)
            let session = try RealPty(
                id: surfaceID,
                cwd: workDir,
                shell: shellPath,
                rows: rows,
                cols: cols,
                scrollbackBytes: scrollbackBytes ?? 1024 * 1024,
                extraEnvironment: extraEnvironment(forSurfaceKey: surfaceID),
                termProgram: identity.name,
                termProgramVersion: identity.version,
                scrollbackURL: KouenPaths.scrollbackFileURL(forSurfaceID: surfaceID)
            )
            session.onExit = { [weak self, weak session] exitStatus in
                self?.removeSurfaceIfCurrent(surfaceID: surfaceID, session: session, exitStatus: exitStatus)
            }
            // Internal monitor subscription (Phase 5): cheap output/bell/idle tracking, drained
            // by `processMonitors`. Lives for the surface's lifetime (cleared on teardown).
            _ = session.subscribe { [weak self] data, _ in self?.noteSurfaceOutput(surfaceKey: surfaceID, data: data) }
            sessions[surfaceID] = session
            if freshlyCreated { injectVersionBannerIfPending(into: session, columns: Int(cols)) }
            // A dead retained pane (`remain-on-exit`) carries its exit status until revived —
            // this spawn IS the revival, so clear it. Idempotent: a plain ensure on a live
            // surface reports no change and commits nothing.
            if let sid = UUID(uuidString: surfaceID), editor.setTabExitStatus(surfaceID: sid, status: nil) {
                commit()
            }
            // Begin reading/exit-watching only now that `onExit` is wired and the surface is in
            // `sessions` — so a child that dies instantly (e.g. a bad shell) is reaped via
            // `removeSurfaceIfCurrent` instead of firing into a nil handler and leaking.
            session.start()
            return surfaceID
        } catch {
            fputs("KouenDaemon surface launch failed for \(surfaceID): \(error)\n", kouenStderr)
            return nil
        }
    }

    /// Inject the version banner into a newly created surface.
    /// - whatsNew is one-shot: consumed on the first new surface after an update.
    /// - welcome shows on every new surface (persistent MOTD); the one-shot flag is
    ///   consumed so it doesn't also trigger a redundant whatsNew after a fresh install.
    /// The `update-banner` option (default on) suppresses all output; the durable ack
    /// for whatsNew is written before the option check so it is never re-shown.
    private func injectVersionBannerIfPending(into session: RealPty, columns: Int) {
        if versionAckRetryNeeded { versionAckRetryNeeded = !versionBannerStore.markSeen() }

        if let banner = pendingVersionBanner, case .whatsNew = banner {
            pendingVersionBanner = nil
            // Ack BEFORE the option check: suppressing still consumes the one-shot.
            versionAckRetryNeeded = !versionBannerStore.markSeen()
            guard optionStore.get("update-banner")?.boolValue ?? true else { return }
            session.injectSyntheticOutput(TerminalBanner.whatsNew(ReleaseNotes.current, columns: columns))
            return
        }

        // Consume the first-run one-shot flag (if present) without re-acking —
        // whatsNew already wrote the durable ack on update; welcome never needs one.
        pendingVersionBanner = nil
        guard optionStore.get("update-banner")?.boolValue ?? true else { return }
        session.injectSyntheticOutput(TerminalBanner.welcome(version: KouenVersion.short, columns: columns))
    }

    private func shellCandidate(for requested: String?) -> String {
        if let requested, !requested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return requested
        }
        return persistedDefaultShell ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    /// Validate the requested shell is executable, falling back (with a log) so a bad
    /// `defaultShell` doesn't produce a silently dead pane (`forkpty` child _exit(127)).
    private static func resolveShell(_ candidate: String) -> String {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: candidate) { return candidate }
        let fallbacks = [ProcessInfo.processInfo.environment["SHELL"], "/bin/zsh", "/bin/bash", "/bin/sh"]
            .compactMap { $0 }
        for fallback in fallbacks where fm.isExecutableFile(atPath: fallback) {
            fputs("KouenDaemon: shell '\(candidate)' is not executable; falling back to '\(fallback)'\n", kouenStderr)
            return fallback
        }
        return candidate
    }

    private func existingWorkingDirectory(_ raw: String?) -> String {
        let fallback = FileManager.default.homeDirectoryForCurrentUser.path
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fallback
        }
        let expanded = (raw as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue {
            return expanded
        }
        var candidate = (expanded as NSString).deletingLastPathComponent
        while !candidate.isEmpty {
            // A removed worktree must land on its repo, never on the `.kouen-worktrees`
            // container itself (no Makefile, no project files — looks like a broken checkout).
            if (candidate as NSString).lastPathComponent != WorktreeManager.worktreeDir,
               FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), isDirectory.boolValue {
                return candidate
            }
            let parent = (candidate as NSString).deletingLastPathComponent
            if parent == candidate { break }
            candidate = parent
        }
        return fallback
    }

    func launchedShellForTesting(surfaceID: String) -> String? {
        sessions[surfaceID]?.launchedShellForTesting
    }

    /// The live shell's cwd for a surface — right after a spawn this is the resolved spawn
    /// cwd, so tests can assert where a split pane landed without new IPC. Test-only.
    func spawnedCwdForTesting(surfaceID: String) -> String? {
        sessions[surfaceID]?.currentWorkingDirectory()
    }

    /// Only called for a tab the user just created (`newTab`/`newTabInWorkspace`), so the
    /// spawn is `freshlyCreated` — eligible for the one-shot version banner.
    private func ensureTabSurfaces(tabID: TabID, shell: String?) {
        let tabs = editor.snapshot.workspaces.flatMap { workspace in workspace.sessions.flatMap { $0.tabs } }
        guard let tab = tabs.first(where: { $0.id == tabID })
        else { return }
        for surfaceID in tab.rootPane.allSurfaceIDs() {
            _ = createOrEnsureSurface(
                surfaceID: surfaceID.uuidString,
                cwd: tab.cwd,
                shell: shell,
                rows: 24,
                cols: 80,
                scrollbackBytes: nil,
                freshlyCreated: true
            )
        }
    }

    /// Only called for a session the user just created (`newSession`) — see
    /// `ensureTabSurfaces` on `freshlyCreated`.
    private func ensureSessionSurfaces(sessionID: SessionID, shell: String?) {
        let allSessions = editor.snapshot.workspaces.flatMap { $0.sessions }
        guard let session = allSessions.first(where: { $0.id == sessionID })
        else { return }
        for tab in session.tabs {
            for surfaceID in tab.rootPane.allSurfaceIDs() {
                _ = createOrEnsureSurface(
                    surfaceID: surfaceID.uuidString,
                    cwd: tab.cwd,
                    shell: shell,
                    rows: 24,
                    cols: 80,
                    scrollbackBytes: nil,
                    freshlyCreated: true
                )
            }
        }
    }

    private func ensureAllSnapshotSurfaces() {
        let now = Date()
        let settings = KouenSettings.load()
        let allTabs = editor.snapshot.workspaces.flatMap({ workspace in workspace.sessions.flatMap { $0.tabs } })
        // Owner of each claimed session ID (surface key). Live panes own their session outright;
        // among restorable panes the first *eligible* one (layout order) owns it. Stale/exhausted
        // panes (.retryable/.expired/inactive) never claim, so they cannot wipe a live or eligible
        // pane's session ID.
        var liveSessionIDs = Set<String>()
        var owners: [String: String] = [:]
        for tab in allTabs {
            for (sid, rec) in tab.rootPane.allSurfaceRecoveries() {
                let key = sid.uuidString
                guard let agentSID = rec.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !agentSID.isEmpty else { continue }
                if sessions[key] != nil, AgentDetector.snapshot(forSurfaceKey: key) != nil {
                    liveSessionIDs.insert(agentSID)
                    owners[agentSID] = key
                }
            }
        }
        for tab in allTabs {
            for (sid, rec) in tab.rootPane.allSurfaceRecoveries() {
                let key = sid.uuidString
                guard sessions[key] == nil,
                      let agentSID = rec.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !agentSID.isEmpty, owners[agentSID] == nil,
                      rec.wasAgentActive, rec.state != .expired,
                      AgentRecoveryPolicy.canAutoResume(rec, now: now) else { continue }
                owners[agentSID] = key
            }
        }

        var didUpdateRecovery = false
        for tab in allTabs {
            for surfaceID in tab.rootPane.allSurfaceIDs() {
                let key = surfaceID.uuidString
                let wasMissing = sessions[key] == nil
                // A repeated command must run in the folder it served, which in a split tab can
                // differ from the tab's.
                let saved = tab.rootPane.surfaceRecovery(surfaceID)
                let relaunchCwd = saved?.relaunchCommand != nil && saved?.wasAgentActive == true ? saved?.cwd : nil
                _ = createOrEnsureSurface(
                    surfaceID: key,
                    cwd: relaunchCwd ?? tab.cwd,
                    shell: nil,
                    rows: 24,
                    cols: 80,
                    scrollbackBytes: nil
                )
                guard wasMissing else { continue }
                // RC-5: the pre-restart agent/subagent chips describe a process that no longer
                // exists; clear them so non-resumed panes never masquerade as "working".
                let priorAgent = tab.paneAgents?[key]
                if AgentDetector.snapshot(forSurfaceKey: key) == nil {
                    editor.setAgent(nil, forSurfaceKey: key)
                    editor.setSubagents([], forSurfaceKey: key)
                    didUpdateRecovery = true
                }
                guard var rec = tab.rootPane.surfaceRecovery(surfaceID) else { continue }
                let trimmedSID = rec.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !trimmedSID.isEmpty, let owner = owners[trimmedSID], owner != key {
                    rec.agentSessionID = nil
                }
                let isLive = AgentDetector.snapshot(forSurfaceKey: key) != nil
                let mode = settings.sessionMode(for: rec.agentKind)
                let sidNow = rec.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var existence = AgentSessionExistence.unknown
                if !isLive, rec.wasAgentActive, !sidNow.isEmpty, AgentRecoveryPolicy.supportsResume(kind: rec.agentKind) {
                    existence = sessionValidator(rec.agentKind, sidNow, rec.cwd, mode)
                }
                let decision = AgentRecoveryPolicy.classifyOnRestore(
                    info: rec,
                    isAlreadyLive: isLive,
                    liveSessionIDs: liveSessionIDs,
                    mode: mode,
                    sessionExistence: existence,
                    now: now
                )
                rec.state = decision.state
                rec.failureReason = decision.failureReason
                rec.lastUpdatedAt = now
                var scheduledCommand: String?
                if let cmd = decision.resumeCommand, let pty = sessions[key] {
                    scheduledCommand = cmd
                    let priorPID = priorAgent?.pid ?? rec.agentPIDAtSave
                    let pidRecordedAt = priorAgent?.lastActivityAt ?? rec.lastUpdatedAt
                    let priorShellPID = rec.shellPIDAtSave
                    if let customOrphanReaper {
                        customOrphanReaper(rec.agentKind, priorPID, rec.agentSessionID)
                    }
                    rec.attemptCount += 1
                    rec.lastRespawnAttemptAt = now
                    if let sid = rec.agentSessionID, !sid.isEmpty {
                        liveSessionIDs.insert(sid)
                    }
                    let customAsyncReaper = self.asyncOrphanReaper
                    let agentKind = rec.agentKind
                    let agentSessionID = rec.agentSessionID
                    let reaperWork: (@Sendable () -> Void)? = customOrphanReaper == nil ? { @Sendable in
                        if let customAsyncReaper {
                            customAsyncReaper(agentKind, priorPID, agentSessionID, pidRecordedAt)
                        } else {
                            Self.reapOrphanedAgent(
                                kind: agentKind,
                                priorPID: priorPID,
                                sessionID: agentSessionID,
                                pidRecordedAt: pidRecordedAt
                            )
                            if let priorShellPID {
                                Self.reapOrphanedShell(pid: priorShellPID, pidRecordedAt: pidRecordedAt)
                            }
                        }
                    } : nil
                    scheduleResumeWrite(surfaceKey: key, pty: pty, command: cmd, beforeWait: reaperWork)
                } else if decision.state == .expired, let pty = sessions[key] {
                    pty.injectSyntheticOutput(Self.expiredNotice(kind: rec.agentKind, sessionID: rec.agentSessionID))
                }
                log(Self.formatRestoreLogLine(
                    surfaceID: key,
                    agentKind: rec.agentKind,
                    sessionID: rec.agentSessionID,
                    state: decision.state,
                    resumeCommand: scheduledCommand
                ))
                editor.setSurfaceRecovery(rec, forSurfaceKey: key)
                didUpdateRecovery = true
            }
        }
        if didUpdateRecovery {
            commit(immediate: false)
        }
    }

    /// Test seam: overwrite a surface's persisted recovery record.
    func testSetRecovery(_ rec: PaneRecoveryInfo, forSurfaceKey key: String) {
        lock.lock(); defer { lock.unlock() }
        editor.setSurfaceRecovery(rec, forSurfaceKey: key)
    }

    /// One-line synthetic terminal notice for an expired/missing session (no unsolicited respawn).
    static func expiredNotice(kind: AgentKind, sessionID: String?) -> Data {
        let sid = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let short = sid.isEmpty ? "" : " \(sid.prefix(8))…"
        let text = "\r\n\u{1B}[33m[Kouen] Previous \(kind.displayName) session\(short) expired or was not found — use Start Fresh or Dismiss.\u{1B}[0m\r\n"
        return Data(text.utf8)
    }

    private func clearDuplicateSessionIDLocked(_ sessionID: String, keepingSurfaceKey ownerKey: String) {
        for tab in editor.snapshot.workspaces.flatMap({ $0.sessions.flatMap(\.tabs) }) {
            for (sid, var rec) in tab.rootPane.allSurfaceRecoveries() {
                let key = sid.uuidString
                guard key != ownerKey,
                      rec.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines) == sessionID else { continue }
                rec.agentSessionID = nil
                editor.setSurfaceRecovery(rec, forSurfaceKey: key)
            }
        }
    }

    /// Format a single-line diagnostic summary for a restored pane's recovery decision.
    /// Never emits the full session ID (uses at most the first 8 characters, or `yes`/`no`).
    public static func formatRestoreLogLine(
        surfaceID: String,
        agentKind: AgentKind,
        sessionID: String?,
        state: AgentRecoveryState,
        resumeCommand: String?
    ) -> String {
        let trimmedSID = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sidField: String
        if trimmedSID.isEmpty {
            sidField = "no"
        } else if trimmedSID.count > 8 {
            sidField = String(trimmedSID.prefix(8))
        } else {
            sidField = "yes"
        }

        let cmdField: String
        if let resumeCommand, !resumeCommand.isEmpty {
            let redacted: String
            if !trimmedSID.isEmpty {
                let replacement = trimmedSID.count > 8 ? "\(trimmedSID.prefix(8))…" : "…"
                redacted = resumeCommand.replacingOccurrences(of: trimmedSID, with: replacement)
            } else {
                redacted = resumeCommand
            }
            cmdField = "\"\(redacted)\""
        } else {
            cmdField = "none"
        }

        return "restore surface=\(surfaceID) kind=\(agentKind.rawValue) sid=\(sidField) state=\(state.rawValue) cmd=\(cmdField)"
    }

    public static let defaultSessionIDResolver: SessionIDResolver = { kind, pid, cwd in
        switch kind {
        case .claudeCode:
            return ClaudeSessionLocator.sessionID(pid: pid)
        case .antigravity:
            return AntigravitySessionLocator.sessionID(pid: pid, surfaceCwd: cwd.isEmpty ? nil : cwd)
        case .codex:
            return CodexSessionLocator.sessionID(pid: pid, surfaceCwd: cwd.isEmpty ? nil : cwd)
        case .copilot:
            return CopilotSessionLocator.sessionID(pid: pid, surfaceCwd: cwd.isEmpty ? nil : cwd)
        default:
            return nil
        }
    }

    struct OrphanProcessInfo: Sendable {
        let ppid: UInt32
        let startTime: Date
        let execName: String
    }

    struct OrphanProcessSeam: Sendable {
        var isAlive: @Sendable (Int32) -> Bool
        var inspect: @Sendable (Int32) -> OrphanProcessInfo?
        var claudeSessionID: @Sendable (Int32) -> String?
        var sendSignal: @Sendable (Int32, Int32) -> Int32
        var sleepMicroseconds: @Sendable (useconds_t) -> Void

        static let live = OrphanProcessSeam(
            isAlive: { pid in kill(pid, 0) == 0 },
            inspect: { pid in
                #if canImport(Darwin)
                var info = proc_bsdinfo()
                let size = MemoryLayout<proc_bsdinfo>.stride
                let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
                guard read == size else { return nil }
                let startTime = Date(
                    timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
                )
                var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
                let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
                let execName: String
                if pathLen > 0 {
                    let bytes = pathBuf.prefix(Int(pathLen)).map { UInt8(bitPattern: $0) }
                    execName = URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self)).lastPathComponent.lowercased()
                } else {
                    execName = withUnsafeBytes(of: info.pbi_name) { raw in
                        let cstr = raw.bindMemory(to: CChar.self)
                        return String(cString: cstr.baseAddress!).lowercased()
                    }
                }
                return OrphanProcessInfo(ppid: info.pbi_ppid, startTime: startTime, execName: execName)
                #else
                return nil
                #endif
            },
            claudeSessionID: { pid in ClaudeSessionLocator.sessionID(pid: pid) },
            sendSignal: { pid, sig in kill(pid, sig) },
            sleepMicroseconds: { usleep($0) }
        )
    }

    public static let defaultOrphanReaper: OrphanReaper = { kind, priorPID, sessionID in
        reapOrphanedAgent(kind: kind, priorPID: priorPID, sessionID: sessionID, pidRecordedAt: nil)
    }

    static func reapOrphanedAgent(
        kind: AgentKind,
        priorPID: Int32?,
        sessionID: String?,
        pidRecordedAt: Date? = nil,
        seam: OrphanProcessSeam = .live,
        sessionsDir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
    ) {
        if let pid = priorPID, pid > 0 {
            terminateIfOrphanedAgent(
                pid: pid,
                kind: kind,
                expectedSessionID: sessionID,
                pidRecordedAt: pidRecordedAt,
                seam: seam
            )
        }
        if kind == .claudeCode, let sid = sessionID, !sid.isEmpty {
            if let files = try? FileManager.default.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil) {
                for url in files where url.pathExtension == "json" {
                    let stem = url.deletingPathExtension().lastPathComponent
                    guard let pid = Int32(stem), pid > 0,
                          let foundSID = ClaudeSessionLocator.sessionID(pid: pid, sessionsDir: sessionsDir),
                          foundSID == sid else { continue }
                    terminateIfOrphanedAgent(
                        pid: pid,
                        kind: kind,
                        expectedSessionID: sid,
                        pidRecordedAt: pidRecordedAt,
                        sessionIDMatched: true,
                        seam: seam
                    )
                }
            }
        }
    }

    static func terminateIfOrphanedAgent(
        pid: Int32,
        kind: AgentKind,
        expectedSessionID: String? = nil,
        pidRecordedAt: Date? = nil,
        sessionIDMatched: Bool = false,
        seam: OrphanProcessSeam = .live
    ) {
        guard pid > 1, seam.isAlive(pid) else { return }
        guard let proc = seam.inspect(pid) else { return }
        // RC-1: after a daemon crash the agent either reparented to launchd (ppid == 1) or is still
        // parented by its prior login shell, which itself was orphaned to launchd.
        var orphanedParentShell: Int32?
        if proc.ppid != 1 {
            let parentPID = Int32(truncatingIfNeeded: proc.ppid)
            guard parentPID > 1, let parent = seam.inspect(parentPID), parent.ppid == 1,
                  Self.shellExecNames.contains(parent.execName) else { return }
            orphanedParentShell = parentPID
        }

        let matchesKind: Bool
        switch kind {
        case .claudeCode:
            matchesKind = proc.execName.contains("claude") || proc.execName == "node"
        case .antigravity:
            matchesKind = proc.execName.contains("agy") || proc.execName.contains("antigravity") || proc.execName == "node"
        default:
            matchesKind = false
        }
        guard matchesKind else { return }

        // Prove process identity before killing: a stale saved PID can be recycled by the OS
        // onto an unrelated orphaned process (e.g. a `node` dev server with ppid == 1).
        let claudeSessionMatches: Bool = {
            if sessionIDMatched { return true }
            guard kind == .claudeCode, let expected = expectedSessionID, !expected.isEmpty else {
                return false
            }
            return seam.claudeSessionID(pid) == expected
        }()
        let startTimeMatches: Bool = {
            guard let recordedAt = pidRecordedAt else { return false }
            return proc.startTime <= recordedAt
        }()
        guard claudeSessionMatches || startTimeMatches else { return }

        _ = seam.sendSignal(pid, SIGTERM)
        var gone = false
        for _ in 0..<6 {
            seam.sleepMicroseconds(50_000)
            if !seam.isAlive(pid) { gone = true; break }
        }
        if !gone { _ = seam.sendSignal(pid, SIGKILL) }
        if let shell = orphanedParentShell {
            _ = seam.sendSignal(shell, SIGHUP)
        }
    }

    static let shellExecNames: Set<String> = ["zsh", "bash", "fish", "sh", "-zsh", "-bash"]

    /// Reap a leaked login shell from a previous daemon: only an orphan (ppid == 1), a known shell,
    /// started no later than the moment its PID was recorded.
    static func reapOrphanedShell(
        pid: Int32,
        pidRecordedAt: Date?,
        seam: OrphanProcessSeam = .live
    ) {
        guard pid > 1, seam.isAlive(pid), let proc = seam.inspect(pid), proc.ppid == 1,
              shellExecNames.contains(proc.execName),
              let recordedAt = pidRecordedAt, proc.startTime <= recordedAt else { return }
        _ = seam.sendSignal(pid, SIGHUP)
    }

    private func isShellReadyForResume(surfaceKey: String) -> Bool {
        monitorLock.lock()
        defer { monitorLock.unlock() }
        guard let m = monitors[surfaceKey] else { return false }
        if m.sawPromptMark { return true }
        return m.sawOutput && Date().timeIntervalSince(m.lastOutput) >= 0.25
    }

    private func scheduleResumeWrite(
        surfaceKey: String,
        pty: RealPty,
        command: String,
        beforeWait: (@Sendable () -> Void)? = nil
    ) {
        let timeout = shellReadinessTimeout
        let writer = customResumeWriter
        DispatchQueue.global(qos: .utility).async { [weak self, weak pty] in
            beforeWait?()
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                guard let self, pty != nil else { return }
                if self.isShellReadyForResume(surfaceKey: surfaceKey) { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            guard let self, let pty else { return }
            self.lock.lock()
            let stillActive = self.sessions[surfaceKey] === pty
            self.lock.unlock()
            guard stillActive else { return }
            let startSequence = pty.replayWithEndSequence(fromSequence: nil).endSequence
            if let writer {
                writer(surfaceKey, command)
            } else {
                pty.write(command + "\r")
            }
            self.scheduleResumeVerification(surfaceKey: surfaceKey, pty: pty, startSequence: startSequence)
        }
    }

    // MARK: Post-resume verification

    private static func stripTerminalEscapes(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
    }

    /// Poll after a resume command was typed: confirm a live agent, or classify the failure.
    private func scheduleResumeVerification(surfaceKey: String, pty: RealPty, startSequence: UInt64) {
        let delays = resumeVerificationDelays
        guard !delays.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self, weak pty] in
            var elapsed: TimeInterval = 0
            for (i, delay) in delays.enumerated() {
                Thread.sleep(forTimeInterval: max(0, delay - elapsed))
                elapsed = delay
                guard let self, let pty else { return }
                let changes = self.agentScan()
                if !changes.isEmpty { self.applyAgentChanges(changes) }
                let tail = Self.stripTerminalEscapes(pty.replay(fromSequence: startSequence))
                self.monitorLock.lock()
                let exitCode = self.monitors[surfaceKey]?.lastCommandExitCode
                self.monitorLock.unlock()
                let outcome = self.evaluateResumeVerification(
                    surfaceKey: surfaceKey,
                    pty: pty,
                    outputTail: tail,
                    exitCode: exitCode,
                    shellInForeground: pty.isShellInForeground(),
                    isFinalCheck: i == delays.count - 1
                )
                if outcome != .pending { return }
            }
        }
    }

    enum ResumeVerificationOutcome: Equatable { case pending, verified, expired, retryable }

    /// Single verification step (internal so tests can drive it without a real CLI/timers).
    @discardableResult
    func evaluateResumeVerification(
        surfaceKey: String,
        pty: RealPty?,
        outputTail: String,
        exitCode: Int32?,
        shellInForeground: Bool,
        isFinalCheck: Bool
    ) -> ResumeVerificationOutcome {
        lock.lock()
        defer { lock.unlock() }
        guard var rec = editor.surfaceRecovery(forSurfaceKey: surfaceKey), rec.state == .resuming else {
            return .verified // already settled (e.g. applyAgentChanges promoted it)
        }
        let now = Date()
        if AgentDetector.snapshot(forSurfaceKey: surfaceKey) != nil {
            rec.state = .recovered
            rec.attemptCount = 0
            rec.failureReason = nil
            rec.lastUpdatedAt = now
            editor.setSurfaceRecovery(rec, forSurfaceKey: surfaceKey)
            commit(immediate: false)
            log("restore-verified surface=\(surfaceKey) state=recovered")
            return .verified
        }
        let failedExit = (exitCode ?? 0) != 0
        guard shellInForeground || failedExit || isFinalCheck else { return .pending }
        guard shellInForeground || failedExit else {
            return .pending
        }
        switch AgentRecoveryPolicy.classifyRuntimeResumeFailure(outputTail: outputTail, exitCode: exitCode, kind: rec.agentKind) {
        case let .sessionExpired(reason):
            rec.state = .expired
            rec.failureReason = reason
            rec.lastUpdatedAt = now
            editor.setSurfaceRecovery(rec, forSurfaceKey: surfaceKey)
            commit(immediate: false)
            pty?.injectSyntheticOutput(Self.expiredNotice(kind: rec.agentKind, sessionID: rec.agentSessionID))
            log("restore-failed surface=\(surfaceKey) state=expired reason=\"\(reason)\"")
            return .expired
        case let .transientFailure(reason):
            rec.state = .retryable
            rec.failureReason = reason
            rec.lastUpdatedAt = now
            editor.setSurfaceRecovery(rec, forSurfaceKey: surfaceKey)
            commit(immediate: false)
            log("restore-failed surface=\(surfaceKey) state=retryable reason=\"\(reason)\"")
            return .retryable
        }
    }

    private func snapshotWithLivePIDsLocked() -> SessionSnapshot {
        var snap = editor.snapshot
        for wi in snap.workspaces.indices {
            for si in snap.workspaces[wi].sessions.indices {
                for ti in snap.workspaces[wi].sessions[si].tabs.indices {
                    snap.workspaces[wi].sessions[si].tabs[ti].rootPane =
                        snap.workspaces[wi].sessions[si].tabs[ti].rootPane.withSurfacePIDs { sid in
                            let childPID = sessions[sid.uuidString]?.currentChildPID ?? 0
                            return childPID > 0 ? Int32(childPID) : nil
                        }
                }
            }
        }
        return snap
    }

    private func retrySurfaceRecoveryLocked(surfaceID: String) -> IPCResponse {
        guard var rec = editor.surfaceRecovery(forSurfaceKey: surfaceID) else {
            return .error("No recovery info for surface")
        }
        if rec.state == .expired {
            return .error("Session expired; use Start Fresh or Dismiss")
        }
        let settings = KouenSettings.load()
        let mode = settings.sessionMode(for: rec.agentKind)
        guard let cmd = AgentRecoveryPolicy.manualRetryCommand(info: rec, mode: mode) else {
            rec.state = .unresolved
            editor.setSurfaceRecovery(rec, forSurfaceKey: surfaceID)
            commit(immediate: false)
            return .error("No resumable session ID for \(rec.agentKind.displayName)")
        }
        if sessions[surfaceID] == nil {
            _ = createOrEnsureSurface(
                surfaceID: surfaceID,
                cwd: rec.cwd,
                shell: nil,
                rows: 24,
                cols: 80,
                scrollbackBytes: nil
            )
        }
        guard let session = sessions[surfaceID] else { return .error("Could not open surface") }
        let now = Date()
        rec.state = .resuming
        rec.wasAgentActive = true
        rec.failureReason = nil
        rec.attemptCount += 1
        rec.lastRespawnAttemptAt = now
        rec.lastUpdatedAt = now
        editor.setSurfaceRecovery(rec, forSurfaceKey: surfaceID)
        commit(immediate: false)
        let startSequence = session.replayWithEndSequence(fromSequence: nil).endSequence
        session.write(cmd + "\r")
        scheduleResumeVerification(surfaceKey: surfaceID, pty: session, startSequence: startSequence)
        return .ok
    }

    /// Start Fresh: drop the stale session ID and launch a brand-new agent in the pane.
    private func startFreshSurfaceRecoveryLocked(surfaceID: String) -> IPCResponse {
        guard var rec = editor.surfaceRecovery(forSurfaceKey: surfaceID) else {
            return .error("No recovery info for surface")
        }
        let mode = KouenSettings.load().sessionMode(for: rec.agentKind)
        guard let cmd = AgentRecoveryPolicy.freshLaunchCommand(info: rec, mode: mode) else {
            return .error("Cannot start a fresh \(rec.agentKind.displayName) session")
        }
        if sessions[surfaceID] == nil {
            _ = createOrEnsureSurface(surfaceID: surfaceID, cwd: rec.cwd, shell: nil, rows: 24, cols: 80, scrollbackBytes: nil)
        }
        guard let session = sessions[surfaceID] else { return .error("Could not open surface") }
        rec.agentSessionID = nil
        rec.failureReason = nil
        rec.attemptCount = 0
        rec.state = .exited
        rec.wasAgentActive = true
        rec.lastUpdatedAt = Date()
        editor.setSurfaceRecovery(rec, forSurfaceKey: surfaceID)
        commit(immediate: false)
        session.write(cmd + "\r")
        return .ok
    }

    /// Dismiss: clear the recovery banner/badge without typing anything into the shell.
    private func dismissSurfaceRecoveryLocked(surfaceID: String) -> IPCResponse {
        guard var rec = editor.surfaceRecovery(forSurfaceKey: surfaceID) else {
            return .error("No recovery info for surface")
        }
        rec.state = .exited
        rec.wasAgentActive = false
        rec.failureReason = nil
        rec.lastUpdatedAt = Date()
        editor.setSurfaceRecovery(rec, forSurfaceKey: surfaceID)
        commit(immediate: false)
        return .ok
    }

    /// Close PTYs for the given surfaces — but only those no longer referenced by
    /// any surviving tab. Linked windows (`link-window`) share surfaces across
    /// tabs/sessions, so a surface lives until its last referencing tab is gone.
    /// Called after the editor mutation, so `editor.snapshot` reflects survivors.
    private func closeSurfaces(_ surfaceIDs: [String]) {
        let stillReferenced = Set(
            editor.snapshot.workspaces
                .flatMap { $0.sessions }
                .flatMap { $0.tabs }
                .flatMap { $0.rootPane.allSurfaceIDs().map(\.uuidString) }
        )
        for surfaceID in surfaceIDs where !stillReferenced.contains(surfaceID) {
            let removed = sessions.removeValue(forKey: surfaceID)
            // The surface is gone from the layout — synchronously drop its persisted scrollback
            // before closing, so no late debounced flush can resurrect the file.
            removed?.deletePersistedScrollback()
            removed?.close()
            // Backstop: when a shell exits naturally (remain-on-exit off), `removeSurfaceIfCurrent`
            // already reaped the RealPty, so `removed` is nil here and the line above is a no-op —
            // remove the file by path so it doesn't linger until the next restart's orphan sweep.
            // The RealPty (and its ScrollbackFile) is gone in that case, so this can't be resurrected.
            try? FileManager.default.removeItem(at: KouenPaths.scrollbackFileURL(forSurfaceID: surfaceID))
            stopPipe(surfaceID: surfaceID)
            surfaceCommands.removeValue(forKey: surfaceID)
            AgentDetector.unregisterRootPID(forSurfaceKey: surfaceID)
            activeAutomationRuns = activeAutomationRuns.filter { $0.value.surfaceID != surfaceID }
            // Drop per-surface state (monitors, verification output, human writes), else it leaks across tab/session/pane churn.
            monitorLock.lock()
            pruneSurfaceStateLocked(surfaceID: surfaceID)
            pruneStaleDirtyTreeCacheLocked()
            monitorLock.unlock()
        }
    }

    // MARK: pipe-pane

    /// Active `pipe-pane` taps: a surface's live output is tee'd to a spawned
    /// shell command's stdin until toggled off (or the surface closes).
    /// @unchecked Sendable: `backlog` is guarded by `backlogLock`; `token` is only assigned under
    /// the registry `lock` (in `startPipe`, before the process can fire `terminationHandler`); the
    /// rest are immutable.
    private final class PanePipe: @unchecked Sendable {
        let process: Process
        let stdin: FileHandle
        var token: UUID?
        /// Tee writes run here so a stalled consumer (full pipe buffer ⇒ blocking write) can't
        /// stall the surface's shared `deliveryQueue` and starve the GUI/attach subscribers.
        private let writerQueue = DispatchQueue(label: "com.vit129.kouen.pipe-pane.write")
        private let backlogLock = NSLock()
        private var backlog = 0
        private let maxBacklog = 4 * 1024 * 1024

        init(process: Process, stdin: FileHandle) {
            self.process = process
            self.stdin = stdin
        }

        /// Tee `data` to the piped command, bounded: past the backlog cap we drop — a tee is
        /// best-effort and must never accumulate without limit behind a stuck consumer.
        func feed(_ data: Data) {
            backlogLock.lock()
            if backlog + data.count > maxBacklog { backlogLock.unlock(); return }
            backlog += data.count
            backlogLock.unlock()
            let stdin = self.stdin
            let count = data.count
            writerQueue.async { [weak self] in
                _ = try? stdin.write(contentsOf: data) // broken pipe (consumer exited) just drops
                guard let self else { return }
                self.backlogLock.lock(); self.backlog -= count; self.backlogLock.unlock()
            }
        }
    }
    private var pipes: [String: PanePipe] = [:]

    /// Caller holds `lock` (invoked from `handle`/`closeSurfaces`), so this talks to
    /// the `RealPty` directly rather than the locking `subscribe` wrappers.
    private func startPipe(surfaceID: String, shellCommand: String) {
        stopPipe(surfaceID: surfaceID)   // one pipe per surface
        guard let session = sessions[surfaceID] else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", shellCommand]
        let stdinPipe = Pipe()
        process.standardInput = stdinPipe
        process.environment = ProcessInfo.processInfo.environment
        let pipe = PanePipe(process: process, stdin: stdinPipe.fileHandleForWriting)
        // Subscribe + register BEFORE run() so the token is set before a fast-exiting command can
        // fire `terminationHandler` (which must cancel exactly this token, never the global set).
        let token = session.subscribe { [weak pipe] data, _ in pipe?.feed(data) }
        pipe.token = token
        pipes[surfaceID] = pipe
        // Auto-tear-down when the piped command exits on its own (e.g. `head -1`); otherwise the
        // subscriber + map entry leak until the surface closes. Scoped by object identity + token
        // so it never wipes a replacement pipe or every subscriber. Runs off-lock on a background
        // queue, so it takes the registry lock itself.
        process.terminationHandler = { [weak self, weak pipe, stdin = pipe.stdin] _ in
            guard let self else {
                try? stdin.close()
                return
            }
            self.lock.lock()
            if let existing = self.pipes[surfaceID], existing === pipe {
                if let token = existing.token { self.sessions[surfaceID]?.cancelSubscription(token: token) }
                try? existing.stdin.close()
                self.pipes.removeValue(forKey: surfaceID)
            }
            self.lock.unlock()
        }
        if (try? process.run()) == nil {
            process.terminationHandler = nil
            // Never log the command itself — a pipe target can carry tokens/paths the user
            // would not want in daemon stderr. The surface id is enough to diagnose.
            fputs("KouenDaemon: pipe-pane failed to launch for surface \(surfaceID)\n", kouenStderr)
            stopPipe(surfaceID: surfaceID)
        }
        try? stdinPipe.fileHandleForReading.close()
    }

    private func stopPipe(surfaceID: String) {
        guard let pipe = pipes.removeValue(forKey: surfaceID) else { return }
        if let token = pipe.token { sessions[surfaceID]?.cancelSubscription(token: token) }
        try? pipe.stdin.close()
        ProcessRunner.terminateWithEscalation(pipe.process)
    }

    /// Whether OSC/program title auto-rename is enabled for the tab owning
    /// `surfaceKey` (per-tab `automatic-rename`, defaulting on).
    private func automaticRenameEnabled(forSurfaceKey surfaceKey: String) -> Bool {
        guard let match = editor.tab(forSurfaceKey: surfaceKey) else { return true }
        return optionStore.get("automatic-rename", scope: .tab, target: match.tabID.uuidString)?.boolValue ?? true
    }

    /// The extra environment a pane's shell receives: Kouen-owned vars (so
    /// nested tools detect Kouen, the `$TMUX` analog) plus the resolved
    /// `set-environment` map for the surface's owning session.
    private func extraEnvironment(forSurfaceKey surfaceKey: String) -> [String: String] {
        var env: [String: String] = [
            "KOUEN": KouenPaths.socketURL.path,
            "KOUEN_SOCK": KouenPaths.socketURL.path,
        ]
        if let cli = Self.kouenCLIExecutableURL() {
            env["KOUEN_CLI"] = cli.path
        }
        // Read by the shell integration's agent wrappers so hand-typed agents get
        // the same mode as Kouen-launched ones. Resolved at pane spawn, like the rest of env.
        let settings = KouenSettings.load()
        env["KOUEN_CLAUDE_SESSION_MODE"] = settings.claudeSessionMode.rawValue
        env["KOUEN_AGY_SESSION_MODE"] = settings.sessionMode(for: .antigravity).rawValue
        env["KOUEN_COPILOT_SESSION_MODE"] = settings.sessionMode(for: .copilot).rawValue
        env["KOUEN_CODEX_SESSION_MODE"] = settings.sessionMode(for: .codex).rawValue
        env["KOUEN_HERMES_SESSION_MODE"] = settings.sessionMode(for: .hermes).rawValue
        let session = sessionID(forSurfaceKey: surfaceKey)
        for (key, value) in environmentStore.resolved(sessionID: session) { env[key] = value }
        env["PATH"] = Self.pathWithKouenTools(env["PATH"] ?? ProcessInfo.processInfo.environment["PATH"])
        return env
    }

    private static func kouenCLIExecutableURL() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let executable = Bundle.main.executableURL {
            candidates.append(executable.deletingLastPathComponent().appendingPathComponent("kouen-cli"))
        }
        candidates.append(KouenPaths.applicationSupport.appendingPathComponent("bin").appendingPathComponent("kouen-cli"))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/kouen-cli"))
        candidates.append(URL(fileURLWithPath: "/usr/local/bin/kouen-cli"))
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    private static func pathWithKouenTools(_ inheritedPath: String?) -> String {
        var dirs: [String] = [
            KouenPaths.applicationSupport.appendingPathComponent("bin").path,
        ]
        if let cli = kouenCLIExecutableURL() {
            dirs.append(cli.deletingLastPathComponent().path)
        }
        let basePath = inheritedPath?.isEmpty == false ? inheritedPath! : "/usr/bin:/bin:/usr/sbin:/sbin"
        dirs += basePath
            .split(separator: ":")
            .map(String.init)

        var seen: Set<String> = []
        let unique = dirs.filter { dir in
            guard !dir.isEmpty, !seen.contains(dir) else { return false }
            seen.insert(dir)
            return true
        }
        return unique.joined(separator: ":")
    }

    private func sessionID(forSurfaceKey surfaceKey: String) -> String? {
        guard let uuid = UUID(uuidString: surfaceKey) else { return nil }
        for ws in editor.snapshot.workspaces {
            for session in ws.sessions {
                for tab in session.tabs where tab.rootPane.allSurfaceIDs().contains(uuid) {
                    return session.id.uuidString
                }
            }
        }
        return nil
    }

    /// Synchronously persist every live surface's buffered scrollback. Called on graceful daemon
    /// shutdown (`DaemonServer.stop`) so the last debounce window of output isn't lost.
    public func flushAllScrollback() {
        lock.lock()
        let live = Array(sessions.values)
        lock.unlock()
        for session in live { session.flushScrollback() }
    }

    /// On startup, delete persisted scrollback files for surfaces no longer in the layout. A clean
    /// shutdown removes a surface's file via `closeSurfaces`, but a crash can leave files behind for
    /// surfaces that were closed in-flight; sweep them so the directory doesn't grow without bound.
    /// Runs in `init` after `ensureAllSnapshotSurfaces`.
    ///
    /// Liveness is the union of live PTYs AND snapshot-referenced surfaces — NOT just `sessions`.
    /// `createOrEnsureSurface` returns nil when the `RealPty` fails to spawn (forkpty EAGAIN/ENOMEM),
    /// leaving the surface in `layout.json` but out of `sessions`; keying the sweep on `sessions`
    /// alone would then permanently delete the history of a surface that respawns fine next boot.
    private func cleanupOrphanScrollbackFiles() {
        let dir = KouenPaths.scrollbackDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return }
        let live = scrollbackLiveSurfaceKeys()
        for file in files where file.pathExtension == "scroll" {
            let surfaceID = file.deletingPathExtension().lastPathComponent
            // Delete only genuine crash orphans — files neither backing a live PTY nor referenced
            // anywhere in the layout.
            if !live.contains(surfaceID) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Surface keys whose persisted scrollback must be preserved on startup: the union of live
    /// PTYs (`sessions`) AND every surface referenced by the snapshot. The snapshot half is what
    /// keeps a failed-to-spawn surface's history (in `layout.json` but absent from `sessions`)
    /// from being swept. `internal` purely so the orphan-sweep safety can be unit-tested.
    func scrollbackLiveSurfaceKeys() -> Set<String> {
        let referenced = Set(editor.snapshot.workspaces
            .flatMap { $0.sessions }.flatMap { $0.tabs }
            .flatMap { $0.rootPane.allSurfaceIDs().map(\.uuidString) })
        return Set(sessions.keys).union(referenced)
    }

    private static let idleShellNames: Set<String> = [
        "zsh", "-zsh", "bash", "-bash", "fish", "-fish",
        "sh", "-sh", "csh", "-csh", "tcsh", "-tcsh",
        "dash", "ksh", "nu", "login"
    ]

    /// Returns human-readable reasons for every active workload currently running inside Kouen
    /// (working agents across `paneAgents`/`agent`/`subagents` and non-shell per-surface PTY commands).
    public func activeWorkSignals() -> [String] {
        lock.lock()
        let snap = editor.snapshot
        let cmds = surfaceCommands
        lock.unlock()
        return Self.activeWorkSignals(in: snap, surfaceCommands: cmds)
    }

    public static func activeWorkSignals(
        in snapshot: SessionSnapshot,
        surfaceCommands: [String: String]
    ) -> [String] {
        var reasons: Set<String> = []
        for workspace in snapshot.workspaces {
            for session in workspace.sessions {
                for tab in session.tabs {
                    if let paneAgents = tab.paneAgents, !paneAgents.isEmpty {
                        for snap in paneAgents.values where snap.activity == .working {
                            reasons.insert("\(snap.kind.displayName) working")
                        }
                    } else if let primary = tab.agent, primary.activity == .working {
                        reasons.insert("\(primary.kind.displayName) working")
                    }
                    if let subs = tab.subagents {
                        for sub in subs where sub.activity == .working {
                            reasons.insert("\(sub.kind.displayName) subagent working")
                        }
                    }
                    var foundPerSurfaceCommand = false
                    for surfaceID in tab.rootPane.allSurfaceIDs() {
                        if let cmd = surfaceCommands[surfaceID.uuidString] {
                            foundPerSurfaceCommand = true
                            if let label = nonShellCommandLabel(cmd) {
                                reasons.insert(label)
                            }
                        }
                    }
                    if !foundPerSurfaceCommand, let cmd = tab.currentCommand,
                       let label = nonShellCommandLabel(cmd) {
                        reasons.insert(label)
                    }
                }
            }
        }
        return reasons.sorted()
    }

    private static func nonShellCommandLabel(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let base = URL(fileURLWithPath: trimmed).lastPathComponent.lowercased()
        guard !idleShellNames.contains(base) else { return nil }
        return trimmed
    }

    private func removeSurfaceIfCurrent(surfaceID: String, session: RealPty?, exitStatus: Int32? = nil) {
        lock.lock()
        guard let session, sessions[surfaceID] === session else { lock.unlock(); return }
        sessions.removeValue(forKey: surfaceID)
        surfaceCommands.removeValue(forKey: surfaceID)
        activeAutomationRuns = activeAutomationRuns.filter { $0.value.surfaceID != surfaceID }
        monitorLock.lock()
        pruneSurfaceStateLocked(surfaceID: surfaceID)
        pruneStaleDirtyTreeCacheLocked()
        monitorLock.unlock()
        // Orderly shutdown: layout/recovery metadata is already saved and frozen.
        if isShuttingDown {
            stopPipe(surfaceID: surfaceID)
            AgentDetector.unregisterRootPID(forSurfaceKey: surfaceID)
            lock.unlock()
            return
        }
        // Natural shell exit must also tear down an active pipe-pane tap, else its `/bin/sh`
        // consumer + write-FD leak (every other close path already calls stopPipe).
        stopPipe(surfaceID: surfaceID)
        AgentDetector.unregisterRootPID(forSurfaceKey: surfaceID)
        // `remain-on-exit` (default on, Kouen's safe default): keep the dead leaf so the
        // surface key still resolves and `respawn-pane` can revive it. Off → close the pane
        // (or the whole tab when it was the pane's last). The close reuses the normal IPC
        // handlers, so it must run off the registry lock — resolve the target here, dispatch
        // there.
        let keep = optionStore.get("remain-on-exit")?.boolValue ?? true
        if keep {
            // The retained dead pane must not keep live-looking metadata: the detector was just
            // unregistered, so no later scanner pass can emit a nil change for this surface —
            // without these clears, list-agents/the tab chips keep showing the old agent
            // and any waiting-notification on a dead pane until respawn.
            editor.setAgent(nil, forSurfaceKey: surfaceID)
            editor.setSubagents([], forSurfaceKey: surfaceID)
            if let sid = UUID(uuidString: surfaceID) {
                editor.clearTabNotification(surfaceID: sid)
                editor.setTabExitStatus(surfaceID: sid, status: exitStatus.map(Int.init))
            }
            commit()
        }
        let toClose = keep ? nil : editor.paneLocation(forSurfaceKey: surfaceID)
        fireHookLocked(.paneExited, surfaceKey: surfaceID)
        lock.unlock()

        if let toClose {
            hookQueue.async { [weak self] in
                guard let self else { return }
                if toClose.paneCount > 1 {
                    _ = self.handle(.killPane(paneID: toClose.paneID))
                } else {
                    _ = self.handleOffLock(.closeTab(tabID: toClose.tabID)) { _ in }
                }
            }
        }
    }

    private static func taskSummary(_ task: KouenTask) -> TaskSummary {
        TaskSummary(
            id: task.id, sessionID: task.sessionID, title: task.title, done: task.done,
            status: TaskSummary.Status(rawValue: task.status.rawValue) ?? (task.done ? .done : .open),
            createdAt: task.createdAt, updatedAt: task.updatedAt, cwd: task.cwd
        )
    }

    private static func worktreeInfoSummary(_ info: WorktreeManager.WorktreeInfo) -> WorktreeInfoSummary {
        WorktreeInfoSummary(path: info.path, branch: info.branch, head: info.head, bare: info.bare, baseBranch: info.baseBranch)
    }

    // MARK: - Automations (P41)

    /// Called by `AutomationScheduler`'s timer (own queue, doesn't hold `lock`) once
    /// per tick. Mirrors how `AgentScanner` calls plain registry methods directly.
    private struct PreparedWorktree: Sendable {
        let path: String
        let parentRepo: String
        let branch: String
    }

    private static func prepareAutomationWorktree(
        _ automation: KouenAutomation,
        now: Date = Date(),
        registry: SurfaceRegistry? = nil
    ) -> PreparedWorktree? {
        let manager = WorktreeManager()
        let base = automation.baseBranch ?? manager.defaultBaseBranch(repoPath: automation.repoPath)
        let (folder, branch) = AutomationWorktreeNaming.names(automationID: automation.id, at: now)
        guard let path = manager.create(
            repoPath: automation.repoPath,
            sessionID: folder,
            branch: branch,
            baseRef: base
        ) else {
            return nil
        }
        launchSetupScriptIfTrusted(parentRepoPath: automation.repoPath, worktreePath: path, registry: registry)
        return PreparedWorktree(path: path, parentRepo: automation.repoPath, branch: branch)
    }

    private func isAutomationActiveLocked(_ id: UUID, now: Date) -> Bool {
        if inFlightAutomationIDs.contains(id) { return true }
        guard var run = activeAutomationRuns[id] else { return false }
        if sessions[run.surfaceID] == nil {
            activeAutomationRuns.removeValue(forKey: id)
            return false
        }
        // Keep the overlap lock during startup until the prompt has been delivered.
        guard run.promptDelivered else { return true }
        // Read per-pane activity so a sibling pane's agent in the same tab cannot release or hold this lock.
        switch paneAgentActivityLocked(forSurfaceKey: run.surfaceID) {
        case .idle, .errored:
            activeAutomationRuns.removeValue(forKey: id)
            return false
        case .working, .awaiting:
            if !run.sawAgent {
                run.sawAgent = true
                activeAutomationRuns[id] = run
            }
            return true
        case nil:
            // Only release when the agent was previously detected on this pane and has now exited,
            // OR after the startup grace (> 30s idle scanner cadence) once the shell owns the foreground.
            if run.sawAgent {
                activeAutomationRuns.removeValue(forKey: id)
                return false
            }
            if let deliveredAt = run.promptDeliveredAt,
               now.timeIntervalSince(deliveredAt) >= Self.automationStartupGrace,
               sessions[run.surfaceID]?.isShellInForeground() == true {
                activeAutomationRuns.removeValue(forKey: id)
                return false
            }
            return true
        }
    }

    public func tickAutomations(now: Date = Date()) {
        acquireRegistryLock()
        automationStore.skipMissed(asOf: now)
        let due = automationStore.dueAutomations(asOf: now)
        var offLock: [KouenAutomation] = []
        for automation in due {
            if isAutomationActiveLocked(automation.id, now: now) {
                automationStore.recordRun(id: automation.id, status: "skipped: previous run active", at: now)
                continue
            }
            let hasPrecheck = !(automation.precheckCommand ?? "").isEmpty
            let isWorktree = automation.effectiveWorkspaceMode == "worktree"
            if hasPrecheck || isWorktree {
                inFlightAutomationIDs.insert(automation.id)
                automationStore.advanceSchedule(id: automation.id, from: now)
                offLock.append(automation)
            } else {
                _ = fireAutomationLocked(automation)
            }
        }
        lock.unlock()
        for automation in offLock {
            runOffLockThenFire(automation)
        }
    }

    private func runOffLockThenFire(_ automation: KouenAutomation) {
        precheckGroup.enter()
        precheckQueue.async { [weak self] in
            defer { self?.precheckGroup.leave() }
            guard let self else { return }
            self.acquireRegistryLock()
            let shuttingDown = self.isShuttingDown
            if shuttingDown { self.inFlightAutomationIDs.remove(automation.id) }
            self.lock.unlock()
            if shuttingDown { return }
            func clearInFlight() {
                self.acquireRegistryLock()
                self.inFlightAutomationIDs.remove(automation.id)
                self.lock.unlock()
            }
            if let cmd = automation.precheckCommand, !cmd.isEmpty {
                let result = PrecheckRunner.run(
                    command: cmd,
                    cwd: automation.repoPath,
                    timeoutSeconds: automation.precheckTimeoutSeconds ?? AutomationOptions.defaultPrecheckTimeoutSeconds
                )
                switch result {
                case .passed:
                    break
                case .failed(let code):
                    clearInFlight()
                    self.automationStore.recordRun(id: automation.id, status: "skipped: precheck exit \(code)")
                    return
                case .timedOut:
                    clearInFlight()
                    self.automationStore.recordRun(id: automation.id, status: "skipped: precheck timed out")
                    return
                case .launchFailed(let msg):
                    clearInFlight()
                    self.automationStore.recordRun(id: automation.id, status: "skipped: precheck failed to start (\(msg))")
                    return
                }
            }

            guard let latest = self.automationStore.get(id: automation.id), latest.enabled else {
                clearInFlight()
                return
            }
            var prepared: PreparedWorktree?
            if latest.effectiveWorkspaceMode == "worktree" {
                guard let wt = Self.prepareAutomationWorktree(latest, registry: self) else {
                    clearInFlight()
                    self.automationStore.recordRun(id: automation.id, status: "error: worktree create failed")
                    return
                }
                prepared = wt
            }

            self.acquireRegistryLock()
            self.inFlightAutomationIDs.remove(automation.id)
            guard !self.isShuttingDown,
                  let fresh = self.automationStore.get(id: automation.id), fresh.enabled else {
                self.lock.unlock()
                if let prepared {
                    Self.cleanupWorktree(WorktreeCleanup(path: prepared.path, parent: prepared.parentRepo))
                }
                return
            }
            let ok = self.fireAutomationLocked(fresh, prepared: prepared)
            self.lock.unlock()
            if !ok, let prepared {
                Self.cleanupWorktree(WorktreeCleanup(path: prepared.path, parent: prepared.parentRepo))
            }
        }
    }

    private static func validateAutomationInputs(
        schedule: AutomationSchedule?,
        options: AutomationOptions?,
        resultingRepoPath: String,
        resultingMode: String,
        resultingAgent: String,
        resultingSessionMode: String
    ) -> String? {
        if let err = schedule?.syntaxError() {
            return err
        }
        if let model = options?.model, !model.isEmpty, !AutomationOptions.isValidModel(model) {
            return "invalid model"
        }
        if let effort = options?.effort, !effort.isEmpty, !AutomationOptions.isValidEffort(effort) {
            return "invalid effort"
        }
        if let cmd = options?.precheckCommand, cmd.count > 4096 {
            return "precheck command too long"
        }
        if let wm = options?.workspaceMode, !wm.isEmpty, !AutomationOptions.allowedWorkspaceModes.contains(wm) {
            return "invalid workspaceMode"
        }
        if let sm = options?.sessionMode, !sm.isEmpty, !AutomationOptions.allowedSessionModes.contains(sm) {
            return "invalid sessionMode"
        }
        if let branch = options?.baseBranch, !branch.isEmpty, !AutomationOptions.isValidBranchName(branch) {
            return "invalid baseBranch"
        }
        if let g = options?.graceSeconds, !AutomationGrace.isValid(g) {
            return "invalid graceSeconds"
        }
        if resultingSessionMode == "reuse" {
            if resultingMode == "worktree" {
                return "reuse needs Current folder workspace"
            }
            if resultingAgent.lowercased() == "auto" {
                return "reuse needs a specific agent (Claude Code)"
            }
            guard let kind = AgentLaunchCommands.kind(from: resultingAgent),
                  AgentLaunchCommands.supportsSessionReuse(kind: kind) else {
                return "agent does not support session reuse"
            }
        }
        if resultingMode == "worktree" {
            // shortcut: .git existence check, not a git call, because handle() runs under the registry lock; the real git failure surfaces as "error: worktree create failed" at run time
            let gitMarker = (resultingRepoPath as NSString).appendingPathComponent(".git")
            if !FileManager.default.fileExists(atPath: gitMarker) {
                return "worktree mode needs a git repository"
            }
        }
        return nil
    }

    /// Spawns a session, launches `automation.agent`, then (after a short delay) types
    /// `automation.prompt` — same steps `.newSession`/`.send` perform under `handle()`.
    /// Callers must already hold `lock` (either `handle()`'s own for `.automationRunNow`,
    /// or `tickAutomations()`'s own acquisition for the scheduler).
    @discardableResult
    private func fireAutomationLocked(_ automation: KouenAutomation, prepared: PreparedWorktree? = nil) -> Bool {
        let workspaceID = automation.workspaceID ?? editor.snapshot.workspaces.first?.id
        let cwd = prepared?.path ?? automation.repoPath
        guard let workspaceID,
              let sessionID = editor.addSession(to: workspaceID, cwd: cwd, name: "Automation")
        else {
            automationStore.recordRun(id: automation.id, status: "error: spawn failed")
            return false
        }
        if let prepared {
            editor.setWorktree(sessionID: sessionID, worktreePath: prepared.path, parentRepoPath: prepared.parentRepo, taskName: "Automation")
        }
        ensureSessionSurfaces(sessionID: sessionID, shell: nil)
        commit()
        fireHookLocked(.afterNewSession)
        fireHookLocked(.sessionCreated)

        guard let ws = editor.snapshot.workspaces.first(where: { $0.id == workspaceID }),
              let session = ws.sessions.first(where: { $0.id == sessionID }),
              let leaf = session.tabs.first?.rootPane.allLeaves().first
        else {
            automationStore.recordRun(id: automation.id, status: "error: surface not ready")
            return false
        }
        let surfaceID = (leaf.activeSurfaceID ?? leaf.surfaceID).uuidString
        activeAutomationRuns[automation.id] = ActiveAutomationRun(surfaceID: surfaceID)
        let settings = KouenSettings.load()
        let resolvedAgent: String
        if automation.agent.lowercased() == "auto" {
            resolvedAgent = AgentRoutingResolver.resolve(
                cwd: automation.repoPath, rules: routingRuleStore.list(),
                defaultAgent: settings.defaultAgentKind
            ).rawValue
        } else {
            resolvedAgent = automation.agent
        }
        let resolvedKind = AgentLaunchCommands.kind(from: resolvedAgent) ?? settings.defaultAgentKind
        // shortcut: resume can still fail at runtime (expired/pruned session) and the daemon cannot see the CLI error, upgrade when the pane output gets a readiness probe
        let plan = AutomationSessionPlan.decide(
            mode: automation.effectiveSessionMode,
            kind: resolvedKind,
            lastSessionID: automation.lastSessionID,
            transcriptExists: { AutomationSessionPlan.claudeTranscriptExists(sessionID: $0) }
        )
        let baselineGeneration = currentOutputGeneration(surfaceKey: surfaceID)
        sessions[surfaceID]?.write(Self.automationLaunchCommand(for: resolvedAgent, automation: automation, plan: plan, settings: settings))

        let prompt = automation.prompt
        let automationID = automation.id
        scheduleAutomationPromptWrite(
            surfaceID: surfaceID,
            automationID: automationID,
            prompt: prompt,
            baselineGeneration: baselineGeneration
        )
        let status: String
        let newSessionID: String?
        switch plan {
        case let .fresh(pinnedID):
            status = "ok"
            newSessionID = pinnedID
        case .resume:
            status = "ok"
            newSessionID = nil
        case let .freshFallback(reason, pinnedID):
            status = "ok (fresh: \(reason))"
            newSessionID = pinnedID
        }
        automationStore.recordRun(id: automationID, status: status)
        if let newSessionID {
            automationStore.recordSessionID(id: automationID, sessionID: newSessionID)
        }
        return true
    }

    private static func automationLaunchCommand(
        for agent: String,
        automation: KouenAutomation,
        plan: AutomationSessionPlan,
        settings: KouenSettings = KouenSettings.load()
    ) -> String {
        switch plan {
        case let .fresh(pinnedID), let .freshFallback(_, pinnedID):
            return settings.resolvedLaunchCommand(
                for: agent,
                model: automation.model,
                effort: automation.effort,
                pinnedSessionID: pinnedID
            )
        case let .resume(id):
            return settings.resolvedLaunchCommand(
                for: agent,
                model: automation.model,
                effort: automation.effort,
                resumeSessionID: id
            )
        }
    }

    private static func automationSummary(_ automation: KouenAutomation) -> AutomationSummary {
        AutomationSummary(
            id: automation.id, repoPath: automation.repoPath, workspaceID: automation.workspaceID,
            agent: automation.agent, prompt: automation.prompt, intervalMinutes: automation.intervalMinutes,
            enabled: automation.enabled, lastRunAt: automation.lastRunAt, lastRunStatus: automation.lastRunStatus,
            nextRunAt: automation.nextRunAt, createdAt: automation.createdAt, updatedAt: automation.updatedAt,
            workspaceMode: automation.workspaceMode, baseBranch: automation.baseBranch,
            schedule: automation.effectiveSchedule,
            precheckCommand: automation.precheckCommand,
            precheckTimeoutSeconds: automation.precheckTimeoutSeconds,
            model: automation.model,
            effort: automation.effort,
            graceSeconds: automation.graceSeconds,
            sessionMode: automation.sessionMode,
            lastSessionID: automation.lastSessionID
        )
    }

    private static func routingRuleSummary(_ rule: AgentRoutingRule) -> AgentRoutingRuleSummary {
        AgentRoutingRuleSummary(
            id: rule.id, order: rule.order, kind: rule.kind.rawValue, pattern: rule.pattern,
            targetAgent: rule.targetAgent.rawValue, enabled: rule.enabled
        )
    }

}
