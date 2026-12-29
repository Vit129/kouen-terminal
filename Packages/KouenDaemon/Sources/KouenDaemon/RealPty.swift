#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import CKouenSys
import Foundation
import KouenCore
import KouenTerminalEngine

public enum PtyError: Error {
    case launchFailed
}

public struct ShellLaunchProfile: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]

    public var argv: [String] { [executable] + arguments }

    public static func make(shell: String) -> ShellLaunchProfile {
        let name = URL(fileURLWithPath: shell).lastPathComponent.lowercased()
        let arguments: [String]
        switch name {
        case "fish":
            arguments = ["--features=no-query-term", "-l"]
        case "zsh", "bash", "sh", "dash", "ksh", "csh", "tcsh":
            arguments = ["-l"]
        case "nu":
            arguments = ["--login"]
        case "pwsh", "powershell":
            arguments = ["-Login"]
        case "xonsh":
            arguments = ["--login"]
        default:
            // Unknown shells should still launch out of the box. Avoid adding a
            // guessed login flag that could make custom shells exit immediately.
            arguments = []
        }
        return ShellLaunchProfile(executable: shell, arguments: arguments)
    }
}

/// PTY-backed shell session built on a genuine `forkpty(3)` master fd so the daemon
/// can keep a long-lived terminal alive across app detach/reattach cycles. Output is
/// fanned to a scrollback ring buffer and to live subscribers (the running app plus
/// any `kouen-cli attach` clients).
///
/// @unchecked Sendable: mutable state is partitioned across three locks —
/// `lifecycleLock` (master fd, childPID, isClosed, readSource), `scrollbackLock`
/// (scrollback buffer + sequence counter), and `subscribersLock` (subscriber table).
public final class RealPty: @unchecked Sendable {
    public let id: DaemonSurfaceID

    private var master: Int32 = -1
    private var childPID: pid_t = -1
    private var isClosed = false
    /// Set once `start()` has begun reading/watching, so it runs at most once. The spawning init
    /// forks the child but defers reading/watching until the owner has wired the exit handler.
    private var started = false
    /// Monotonic child-generation counter. Bumped on every spawn/respawn/close so a
    /// stale `watchForExit`/read-source from a prior generation (e.g. the shell we just
    /// SIGTERM'd during a respawn) bails out instead of tearing down — or firing
    /// `onExit` for — the child that replaced it. The previous code let the old
    /// exit-watcher's `close()` kill the freshly respawned shell.
    private var generation: UInt64 = 0
    private let reviewInstance = UUID()
    /// Exit status the `waitpid` watcher reaped, tagged with its child's generation. The EOF
    /// path usually wins the `isClosed` race but cannot reap the zombie (the watcher's blocked
    /// `waitpid` claims it) — it reads this record to still deliver a real status to `onExit`.
    /// Guarded by `lifecycleLock`.
    private var reapedExit: (generation: UInt64, status: Int32?)?
    /// Generations whose `waitpid` watcher has already returned (i.e. that child has been reaped
    /// and its PID may now be recycled to an unrelated process). `reapedExit` is a SINGLE slot
    /// overwritten on every reap, so it can't answer "was generation N reaped?" once a later
    /// generation also dies — the SIGKILL escalation must consult this set instead, or it could
    /// fall through to `kill(pid, …)` on a recycled PID. Generations are monotonic, so once a
    /// generation older than every live escalation's `dyingGeneration` is recorded it can never
    /// be queried again; the set is pruned to a small bound on insert. Guarded by `lifecycleLock`.
    private var reapedGenerations: Set<UInt64> = []
    /// Generations with an outstanding SIGKILL-escalation timer — the ONLY generations whose
    /// reaped-ness is ever queried (`scheduleKillEscalation`). A reaped generation must stay in
    /// `reapedGenerations` until its escalation fires, or the escalation would read "not reaped"
    /// and SIGKILL a possibly-recycled PID. So eviction must never drop a generation in this set.
    /// Bounded by how many escalations can be live at once (killGrace / respawn interval) — small.
    /// Guarded by `lifecycleLock`.
    private var pendingEscalations: Set<UInt64> = []
    /// Soft bound on `reapedGenerations`: evict down to this many, but NEVER an entry whose
    /// escalation is still pending (see `pendingEscalations`) — a fixed cap alone could drop a
    /// reaped generation that still has a live timer when ≥cap reaps land inside one grace window.
    private static let maxReapedGenerationsTracked = 32
    /// Descendant PIDs (with start-time tokens) observed while this PTY was alive, so processes
    /// that later double-fork / reparent to `launchd` (`ppid == 1`) are still terminated on close.
    /// Known limit: a process that daemonizes faster than one `descendantTrackingInterval` tick
    /// before being observed cannot be recovered via `ppid` walk. Guarded by `lifecycleLock`.
    private var rememberedDescendants: [Int32: ProcessStartToken] = [:]
    private let lifecycleLock = NSLock()

    /// Shared periodic tracker across all live `RealPty` instances: performs a single
    /// `ProcessScan.ProcessSnapshot.capture()` (`proc_listpids`) per tick and updates every
    /// active PTY's `rememberedDescendants`. Runs only while at least one PTY is registered.
    static let descendantTrackingInterval: TimeInterval = 1.0
    private static let descendantTracker = DescendantTracker()

    private final class WeakPtyRef {
        weak var pty: RealPty?
        init(_ pty: RealPty) { self.pty = pty }
    }

    private final class DescendantTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let queue = DispatchQueue(label: "com.vit129.kouen.realpty.descendant-tracker")
        private var trackedPtys: [ObjectIdentifier: WeakPtyRef] = [:]
        private var timer: DispatchSourceTimer?

        func register(_ pty: RealPty) {
            let key = ObjectIdentifier(pty)
            lock.lock()
            trackedPtys[key] = WeakPtyRef(pty)
            if timer == nil {
                let source = DispatchSource.makeTimerSource(queue: queue)
                source.schedule(
                    deadline: .now() + RealPty.descendantTrackingInterval,
                    repeating: RealPty.descendantTrackingInterval,
                    leeway: .milliseconds(150)
                )
                source.setEventHandler { [weak self] in
                    self?.tick()
                }
                source.resume()
                timer = source
            }
            lock.unlock()
        }

        func unregister(_ pty: RealPty) {
            let key = ObjectIdentifier(pty)
            lock.lock()
            trackedPtys.removeValue(forKey: key)
            if trackedPtys.isEmpty {
                timer?.cancel()
                timer = nil
            }
            lock.unlock()
        }

        private func tick() {
            lock.lock()
            var activePtys: [RealPty] = []
            var deadKeys: [ObjectIdentifier] = []
            for (key, ref) in trackedPtys {
                if let pty = ref.pty {
                    activePtys.append(pty)
                } else {
                    deadKeys.append(key)
                }
            }
            for key in deadKeys { trackedPtys.removeValue(forKey: key) }
            if trackedPtys.isEmpty {
                timer?.cancel()
                timer = nil
            }
            lock.unlock()

            guard !activePtys.isEmpty else { return }

            var targets: [(pty: RealPty, pid: pid_t)] = []
            for pty in activePtys {
                pty.lifecycleLock.lock()
                let closed = pty.isClosed
                let pid = pty.childPID
                pty.lifecycleLock.unlock()
                if !closed && pid > 1 {
                    targets.append((pty: pty, pid: pid))
                }
            }
            guard !targets.isEmpty else { return }

            // Single proc_listpids pass shared across every live PTY.
            let snapshot = ProcessScan.ProcessSnapshot.capture()
            let selfPID = getpid()

            for target in targets {
                let descendants = snapshot.descendantTreeBottomUp(rootedAt: target.pid)
                target.pty.lifecycleLock.lock()
                guard !target.pty.isClosed, target.pty.childPID == target.pid else {
                    target.pty.lifecycleLock.unlock()
                    continue
                }
                // Prune exited processes or PIDs whose start token changed (PID reuse).
                var surviving = target.pty.rememberedDescendants.filter { pid, token in
                    snapshot.tokens[pid] == token
                }
                let rememberedPIDs = Array(surviving.keys)
                for desc in descendants where desc.pid > 1 && desc.pid != selfPID && desc.pid != target.pid {
                    surviving[desc.pid] = desc.startToken
                }
                for remPID in rememberedPIDs {
                    for desc in snapshot.descendantTreeBottomUp(rootedAt: remPID)
                        where desc.pid > 1 && desc.pid != selfPID && desc.pid != target.pid {
                        surviving[desc.pid] = desc.startToken
                    }
                }
                target.pty.rememberedDescendants = surviving
                target.pty.lifecycleLock.unlock()
            }
        }
    }

    private static func registerForDescendantTracking(_ pty: RealPty) {
        descendantTracker.register(pty)
    }

    private static func unregisterFromDescendantTracking(_ pty: RealPty) {
        descendantTracker.unregister(pty)
    }

    private let readQueue = DispatchQueue(label: "com.vit129.kouen.realpty.read")
    private var readSource: DispatchSourceRead?
    /// Reused across read wakeups — `readQueue` is serial and every generation's read source runs on
    /// it, so this is single-owner and never raced. Allocating + zero-filling a fresh 64 KiB buffer
    /// *per wakeup* was a measured hot-path cost: the macOS PTY hands out only ~1 KiB per read, so a
    /// flood fires this handler tens of thousands of times a second and that per-wakeup `memset`
    /// was the largest single per-segment cost. Reusing one buffer raised end-to-end drain from
    /// ≈42 to ≈48 MB/s in the `real_pty_end_to_end_drain` benchmark (the raw read ceiling is ≈75).
    private var readBuffer = [UInt8](repeating: 0, count: 64 * 1024)
    /// `readQueue`-confined throttle for `AgentDetector.recordActivity` (see `handleOutput`).
    private var lastActivityRecordUptime: UInt64 = 0
    /// `readQueue`-confined accumulator for the OSC 26 byte-scan (see `scanForAgentStatusOSC`).
    /// Capped at `oscScanBufferCap` — an OSC 26 payload is always short, so anything beyond
    /// the cap with no complete sequence is ordinary output, not a stalled escape sequence.
    private var oscScanBuffer = Data()
    private static let oscScanBufferCap = 4096
    private static let oscAgentStatusMarker = Data("\u{1b}]26;".utf8)
    private static let osc94Marker = Data("\u{1b}]9;4;".utf8)
    /// Subscriber fan-out runs here, NOT on `readQueue`: a slow or misbehaving subscriber handler
    /// must not stall PTY reads (which would back-pressure the shell and every other subscriber of
    /// this surface). Output is enqueued in read order onto this *serial* queue, so each subscriber
    /// still sees chunks in order. Bounded in practice — the real subscriber (`DaemonServer`) hands
    /// each chunk to its own queue with a write-backlog cap and drops a stuck client — so this
    /// queue can't grow without bound.
    private let deliveryQueue = DispatchQueue(label: "com.vit129.kouen.realpty.deliver")
    /// Blocking PTY-master `write()`s run here, never on the caller's thread. `SurfaceRegistry`
    /// dispatches input (`sendData`) while holding the registry lock on the daemon's serial IPC
    /// queue; a blocking write to a flow-controlled (C-s) or full PTY buffer there would wedge the
    /// WHOLE daemon (every other surface's IPC blocks on the lock). Offloading to this serial queue
    /// keeps the blast radius to this one surface's input — which matches terminal flow-control
    /// semantics — while the daemon keeps serving everyone else. Serial ⇒ keystrokes stay ordered;
    /// no userspace buffering ⇒ no dropped input.
    private let writeQueue = DispatchQueue(label: "com.vit129.kouen.realpty.write")
    /// Delayed-SIGKILL escalation timers (`scheduleKillEscalation`) run here, off every
    /// hot path. Shared (static) so escalations cleanly outlive a closed and deallocated `RealPty`.
    /// A child that ignores SIGTERM+SIGHUP would otherwise leave the `watchForExit`
    /// `waitpid(pid, …, 0)` blocked forever, leaking that thread for the daemon's lifetime.
    private static let killQueue = DispatchQueue(label: "com.vit129.kouen.realpty.kill")
    /// Grace period after SIGTERM before escalating to SIGKILL. Long enough for a well-behaved
    /// shell to drain and exit on its own (so we don't `SIGKILL` it mid-teardown), short enough
    /// that a TERM-ignoring child is reaped promptly.
    private let killGrace: DispatchTimeInterval = .milliseconds(2500)

    public var onOutput: ((Data) -> Void)?
    /// Fired once when the child for the current generation dies. Carries the decoded exit
    /// status when the `waitpid` watcher observed it (exit code, or 128+signal for a signalled
    /// child, shell-convention); nil when only EOF was observed (e.g. the read loop won the
    /// race, or a failed respawn tears the surface down with no child to reap).
    public var onExit: ((_ exitStatus: Int32?) -> Void)?

    /// Append-only ring buffer of terminal output bytes. Indexed by sequence
    /// number so reattaching clients can request "give me everything since N".
    private struct ScrollbackEntry {
        let sequence: UInt64
        var data: Data
    }
    struct ScrollbackReplaySegment: Sendable, Equatable {
        let sequence: UInt64
        let data: Data

        init(sequence: UInt64, data: Data) {
            self.sequence = sequence
            self.data = data
        }
    }
    private var scrollback: [ScrollbackEntry] = []
    // Index of the first live entry. Eviction advances this (O(1)) instead of `removeFirst()`
    // (O(n) on the PTY read hot path); the dead prefix is physically compacted in one batched
    // shift once it grows large, so steady-state eviction is ≈O(1) amortized.
    private var scrollbackHead = 0
    private var scrollbackBytes: Int = 0
    private var maxScrollbackBytes: Int
    private var nextSequence: UInt64 = 1
    private var reviewOutputStart: UInt64 = 1
    private let scrollbackLock = NSLock()
    /// Optional on-disk persistence of the scrollback (set when the surface is created with a
    /// `scrollbackURL`), so history survives a daemon restart/crash and reattach replays it.
    private let scrollbackFile: ScrollbackFile?

    /// Subscribers receive raw output. Multiple subscribers can attach (the
    /// running app + any number of `kouen-cli attach` clients).
    private var subscribers: [UUID: (Data, UInt64) -> Void] = [:]
    private var subscriberSnapshot: [(Data, UInt64) -> Void] = []  // rebuilt on change; avoids Array(dict.values) per chunk
    private let subscribersLock = NSLock()

    /// Extra environment injected into the child shell on spawn *and* respawn
    /// (Kouen-owned `$KOUEN`/`$KOUEN_SURFACE` plus user `set-environment`).
    private let extraEnvironment: [String: String]

    /// The shell this surface was spawned with — reused verbatim on `respawn` so a respawned
    /// pane keeps the exact shell it started with (not whatever `$SHELL` happens to be now).
    private let shell: String
    var launchedShellForTesting: String { shell }
    /// The live child PID (lock-guarded read), exposed only so the SIGKILL-escalation tests can
    /// assert a TERM-ignoring child is actually reaped within the grace window.
    var childPIDForTesting: pid_t {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }; return childPID
    }

    /// Test hook: drive the reap-record bookkeeping deterministically (no PTY/timing) so the
    /// respawn-then-both-die-within-grace sequence — where a later generation's reap overwrites
    /// the single-slot `reapedExit` — can be asserted against the SET the escalation actually
    /// consults. Mirrors what `watchForExit` records.
    func recordReapedGenerationForTesting(_ gen: UInt64, status: Int32? = nil) {
        lifecycleLock.lock()
        reapedExit = (gen, status)
        recordReapedGenerationLocked(gen)
        lifecycleLock.unlock()
    }

    /// Test hook: the answer the SIGKILL escalation uses for "was `gen` reaped?".
    func wasGenerationReapedForTesting(_ gen: UInt64) -> Bool {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        return reapedGenerations.contains(gen)
    }

    /// Test hook: current tracked-generation count, to assert the prune bound.
    var reapedGenerationCountForTesting: Int {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        return reapedGenerations.count
    }

    /// Test hook: mark `gen` as having a live SIGKILL escalation (as `scheduleKillEscalation`
    /// does), so the prune-protection for still-pending escalations can be exercised deterministically.
    func markEscalationPendingForTesting(_ gen: UInt64) {
        lifecycleLock.lock()
        pendingEscalations.insert(gen)
        lifecycleLock.unlock()
    }

    /// `TERM_PROGRAM` / `TERM_PROGRAM_VERSION` exported to the child — the terminal-identity the
    /// daemon advertises so capability-detecting tools (Claude Code) recognize Kouen and enable
    /// the Kitty keyboard protocol. Empty = not set. Captured at init and reused verbatim on
    /// respawn, so an identity change applies to newly-created panes (like `TERM`).
    private let termProgram: String
    private let termProgramVersion: String

    public init(
        id: DaemonSurfaceID,
        cwd: String,
        shell: String,
        rows: UInt16 = 24,
        cols: UInt16 = 80,
        scrollbackBytes: Int = 1024 * 1024,
        extraEnvironment: [String: String] = [:],
        termProgram: String = "",
        termProgramVersion: String = "",
        scrollbackURL: URL? = nil
    ) throws {
        self.id = id
        self.termProgram = termProgram
        self.termProgramVersion = termProgramVersion
        self.maxScrollbackBytes = scrollbackURL == nil
            ? scrollbackBytes
            : max(scrollbackBytes, ScrollbackFile.minimumRetentionCap)
        self.extraEnvironment = extraEnvironment
        self.shell = shell

        // Seed the in-memory ring from any persisted history BEFORE the fresh shell starts
        // writing, so a reattach after a daemon restart replays what was last on screen and
        // new output simply continues after it. Chunked (not one giant entry) so the ring's
        // per-entry eviction stays granular as new output pushes the oldest history out.
        if let scrollbackURL {
            self.scrollbackFile = ScrollbackFile(url: scrollbackURL, retentionCap: maxScrollbackBytes)
            let history = ScrollbackFile.loadTail(url: scrollbackURL, maxBytes: maxScrollbackBytes)
            if !history.isEmpty {
                let chunkSize = 16 * 1024
                var seq: UInt64 = 1
                var offset = 0
                while offset < history.count {
                    let end = min(offset + chunkSize, history.count)
                    let slice = history.subdata(in: offset ..< end)
                    scrollback.append(ScrollbackEntry(sequence: seq, data: slice))
                    // `self.` is required: the init parameter `scrollbackBytes` (a let) shadows the
                    // stored property here.
                    self.scrollbackBytes += slice.count
                    seq &+= UInt64(slice.count)
                    offset = end
                }
                nextSequence = seq
            }
        } else {
            self.scrollbackFile = nil
        }

        // Prepare everything the child needs BEFORE forking. Between fork and exec a
        // child may only call async-signal-safe functions, so it must not malloc —
        // `setenv`/`strdup` do. We build argv + a full envp here (parent side) and the
        // child only calls `chdir` + `execve`, both async-signal-safe. (Doing this in
        // the child is what made the PTY fragile under heavily-threaded callers.)
        let argvStrings = ShellLaunchProfile.make(shell: shell).argv
        let argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]

        var environment = ProcessInfo.processInfo.environment
        let lang = environment["LANG"] ?? ""
        if lang.isEmpty || lang == "C" || lang == "POSIX" || lang == "C.UTF-8" || !lang.lowercased().contains("utf") {
            let baseLang = (Locale.current.language.languageCode?.identifier ?? "en").lowercased()
            let resolved: String
            switch baseLang {
            case "zh": resolved = "zh_CN.UTF-8"
            case "ja": resolved = "ja_JP.UTF-8"
            case "ko": resolved = "ko_KR.UTF-8"
            case "de": resolved = "de_DE.UTF-8"
            case "fr": resolved = "fr_FR.UTF-8"
            case "es": resolved = "es_ES.UTF-8"
            case "it": resolved = "it_IT.UTF-8"
            case "nl": resolved = "nl_NL.UTF-8"
            case "pt": resolved = "pt_BR.UTF-8"
            case "ru": resolved = "ru_RU.UTF-8"
            default:   resolved = "en_US.UTF-8"
            }
            environment["LANG"] = resolved
        }
        environment["TERM"] = "xterm-256color"
        // Advertise 24-bit color so TUIs (Claude Code, etc.) emit truecolor instead of
        // downgrading to the muted 256-color cube. The renderer passes truecolor through
        // verbatim, so program output renders exactly as the program intends.
        environment["COLORTERM"] = "truecolor"
        environment["KOUEN_SURFACE"] = id
        // Terminal identity. Set alongside TERM/COLORTERM (intrinsic terminal vars, not user env)
        // and BEFORE the extraEnvironment merge so a user `set-environment TERM_PROGRAM=…` wins.
        if !termProgram.isEmpty {
            environment["TERM_PROGRAM"] = termProgram
            environment["TERM_PROGRAM_VERSION"] = termProgramVersion
        }
        // `KOUEN` (the $TMUX analog the OSC 133 scripts gate on) + session `set-environment`
        // vars come in via extraEnvironment from SurfaceRegistry.
        for (key, value) in extraEnvironment { environment[key] = value }
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]

        let cwdC = strdup(cwd)
        func freeChildStrings() {
            cwdC.map { free($0) }
            argv.forEach { $0.map { free($0) } }
            envp.forEach { $0.map { free($0) } }
        }

        guard let spawned = Self.spawnOnPTY(argv: argv, envp: envp, cwd: cwdC, rows: rows, cols: cols) else {
            freeChildStrings()
            throw PtyError.launchFailed
        }
        // Parent: the child holds its own copy-on-write view; free ours.
        freeChildStrings()
        markReviewOutputStart()
        lifecycleLock.lock()
        generation &+= 1
        self.master = spawned.master
        self.childPID = spawned.pid
        lifecycleLock.unlock()
        AgentDetector.registerRootPID(spawned.pid, forSurfaceKey: id)
        // NB: reading + exit-watching are NOT started here — see `start()`. The child is forked
        // (so its buffered output and eventual exit are captured once we begin), but the owner must
        // wire `onExit`/`onOutput` before we can deliver an exit: a child that dies in the
        // init→assign window (execve failure → instant EOF) would otherwise fire `onExit` while it
        // is still nil, losing the exit and leaking the dead surface.
    }

    /// Begin reading output and watching for the child's exit. Deliberately separate from `init`
    /// so the owner wires `onExit`/`onOutput` FIRST (see the note in the spawning init). Assigning
    /// the handlers before this call also gives the cross-thread reads on the read/watch threads a
    /// clean happens-before — the handlers are write-once, set before `start()` dispatches the
    /// read source and exit watcher — so there is no formal data race on them. Idempotent.
    public func start() {
        lifecycleLock.lock()
        guard !started, !isClosed, master >= 0, childPID > 0 else { lifecycleLock.unlock(); return }
        started = true
        let fd = master
        let pid = childPID
        let gen = generation
        lifecycleLock.unlock()
        startReading(fd: fd, generation: gen)
        watchForExit(pid: pid, generation: gen)
        Self.registerForDescendantTracking(self)
    }

    /// No-spawn initializer for deterministic unit tests of the reap-record bookkeeping
    /// (`recordReapedGenerationLocked` + the SIGKILL escalation's set lookup). Forks no shell
    /// and binds no fd, so it runs in the normal `swift test` pass (outside the live-PTY gate).
    /// `forTesting` is a required, otherwise-unused label so this can never be selected by
    /// production call sites.
    init(forTesting: Void) {
        self.id = UUID().uuidString
        self.termProgram = ""
        self.termProgramVersion = ""
        self.maxScrollbackBytes = 0
        self.extraEnvironment = [:]
        self.shell = "/bin/sh"
        self.scrollbackFile = nil
    }

    func reviewTarget(for agent: AgentSnapshot) -> ReviewFeedbackTarget? {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard let birth = reviewAgentBirthLocked(agent.pid) else { return nil }
        return ReviewFeedbackTarget(surfaceID: id, ptyInstance: reviewInstance, generation: generation,
                                    agentPID: agent.pid, agentBirth: birth, agentKind: agent.kind)
    }

    func reviewAgentDirectory(_ pid: Int32) -> String? { Self.cwd(for: pid) }

    private func reviewAgentBirthLocked(_ pid: Int32) -> String? {
        guard !isClosed, master >= 0, pid > 1, pid != childPID else { return nil }
        let group = getpgid(pid)
        guard group > 0, group != childPID, tcgetpgrp(master) == group else { return nil }
        return SSHTunnelProcessIdentity.read(pid)?.birth
    }

    var reviewOutputSequence: UInt64 {
        scrollbackLock.lock()
        defer { scrollbackLock.unlock() }
        return nextSequence
    }

    private func markReviewOutputStart() {
        scrollbackLock.lock()
        reviewOutputStart = nextSequence
        scrollbackLock.unlock()
    }

    /// A multiline paste sent to a client without bracketed paste could submit a command.
    /// Observe its DEC mode from this PTY generation's output. Persisted history can contain
    /// mode changes from an old process, so it cannot establish the current paste mode.
    func reviewPasteSequence() -> UInt64? {
        let (segments, start, sequence) = scrollbackLock.withLock {
            let limit = UInt64(1024 * 1024)
            let start = max(reviewOutputStart, nextSequence - min(nextSequence, limit))
            let segments = scrollback[scrollbackHead...]
                .filter { $0.sequence &+ UInt64($0.data.count) > start }
                .map { ScrollbackReplaySegment(sequence: $0.sequence, data: $0.data) }
            return (segments, start, nextSequence)
        }
        guard let terminal = KouenGridTerminal(cols: 80, rows: 24) else { return nil }
        terminal.feed(Self.replayData(from: segments, fromSequence: start))
        guard terminal.modes.bracketedPaste, sequence == reviewOutputSequence else { return nil }
        return sequence
    }

    public func write(_ data: Data) { enqueueWrite(data) }

    func enqueueWrite(_ data: Data, reviewTarget: ReviewFeedbackTarget? = nil,
                      agentDirectory: String? = nil, outputSequence: UInt64? = nil) {
        guard !data.isEmpty else { return }
        // Off the caller's thread (see `writeQueue`): the daemon must never block on a full PTY.
        writeQueue.async { [weak self] in
            guard let self else { return }
            // Take a PRIVATE dup of the master under the lock rather than writing the bare
            // snapshot. A PTY write blocks when the buffer is flow-controlled (C-s) or full, and
            // the loop re-issues after EINTR/partial writes — a wide window during which close()/
            // respawn() can sysClose(master) and let the OS recycle that fd number to an unrelated
            // descriptor (another surface's PTY, a client socket, the listen socket). Writing input
            // bytes there would corrupt it. The dup owns a distinct fd the OS won't recycle until we
            // close it and keeps the original PTY open, so the write can only ever reach this PTY.
            self.lifecycleLock.lock()
            if let target = reviewTarget,
               target.ptyInstance != self.reviewInstance || target.generation != self.generation
                   || self.reviewAgentBirthLocked(target.agentPID) != target.agentBirth
                   || self.reviewAgentDirectory(target.agentPID) != agentDirectory
                   || self.reviewOutputSequence != outputSequence {
                self.lifecycleLock.unlock()
                return
            }
            let fd = self.master
            let dupFd = fd >= 0 ? sysDup(fd) : -1
            self.lifecycleLock.unlock()
            guard dupFd >= 0 else { return }
            defer { sysClose(dupFd) }
            data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                guard let base = buffer.baseAddress else { return }
                var written = 0
                while written < buffer.count {
                    let result = sysWrite(dupFd, base.advanced(by: written), buffer.count - written)
                    if result < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    written += result
                }
            }
        }
    }

    public func write(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        write(data)
    }

    /// Terminate the child shell and respawn a new one with the same surface
    /// ID, same env, same cwd. The scrollback is preserved unless
    /// `clearHistory` is true — letting users either keep their context or
    /// start clean depending on intent. Surface subscribers keep their
    /// subscription (it's keyed by surface ID, not shell PID), so the GUI and
    /// any `kouen-cli attach` simply see fresh output begin.
    public func respawn(clearHistory: Bool, fallbackCwd: String? = nil) {
        lifecycleLock.lock()
        let oldPID = childPID
        let oldFD = master
        let oldSource = readSource
        let oldRows: UInt16
        let oldCols: UInt16
        var probedRows: UInt16 = 0
        var probedCols: UInt16 = 0
        if oldFD >= 0, kouen_pty_get_winsize(oldFD, &probedRows, &probedCols) == 0 {
            oldRows = probedRows
            oldCols = probedCols
        } else {
            oldRows = 24
            oldCols = 80
        }
        // Advance the generation so the old child's exit-watcher and read-source
        // recognise they've been superseded and bail (instead of running close()/
        // onExit against the shell we're about to spawn). `dyingGeneration` is the
        // pre-bump value the SIGTERM'd child was tagged with — used by the SIGKILL
        // escalation so a TERM-ignoring old shell can't leak its blocked waitpid thread.
        let dyingGeneration = generation
        generation &+= 1
        readSource = nil
        master = -1
        childPID = -1
        isClosed = false
        let oldRemembered = rememberedDescendants
        rememberedDescendants.removeAll()
        lifecycleLock.unlock()

        // Probe the old child's cwd while it may still be alive — after SIGTERM the PID
        // disappears and proc_pidinfo fails, which would lose the directory the user was in.
        let inheritedCwd = oldPID > 0 ? Self.cwd(for: oldPID) : nil
        if oldPID > 0 {
            terminateProcessTree(rootPID: oldPID, dyingGeneration: dyingGeneration, remembered: oldRemembered)
        }
        if let oldSource {
            oldSource.cancel()
        } else if oldFD >= 0 {
            sysClose(oldFD)
        }
        if clearHistory {
            scrollbackLock.lock()
            scrollback.removeAll()
            scrollbackHead = 0
            scrollbackBytes = 0
            nextSequence = 1
            reviewOutputStart = 1
            scrollbackLock.unlock()
            scrollbackFile?.reset()
        }
        // Spawn a new shell, reusing the cwd of the previous process when it was still
        // alive to probe, else the caller-supplied last-known tab cwd (a shell that
        // exited naturally has no PID to probe), else the home directory. The shell is
        // the one this surface was created with.
        let rememberedCwd = (fallbackCwd?.isEmpty == false) ? fallbackCwd : nil
        let cwd = inheritedCwd ?? rememberedCwd ?? FileManager.default.homeDirectoryForCurrentUser.path
        do {
            try restartChild(cwd: cwd, shell: shell, rows: oldRows, cols: oldCols)
        } catch {
            fputs("KouenDaemon: respawn failed for \(id): \(error)\n", kouenStderr)
            // The surface now has no live child, no read source, and would never fire `onExit` —
            // a zombie surface the GUI/attach clients hang attached to. Tear it down + notify
            // subscribers so `SurfaceRegistry` reaps it exactly like a normal shell exit.
            lifecycleLock.lock()
            let gen = generation
            lifecycleLock.unlock()
            childEnded(generation: gen)
        }
    }

    public func clearHistory() {
        scrollbackLock.lock()
        scrollback.removeAll()
        scrollbackHead = 0
        scrollbackBytes = 0
        nextSequence = 1
        reviewOutputStart = 1
        scrollbackLock.unlock()
        scrollbackFile?.reset()
    }

    private func restartChild(cwd: String, shell: String, rows: UInt16, cols: UInt16) throws {
        let argvStrings = ShellLaunchProfile.make(shell: shell).argv
        let argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]

        var environment = ProcessInfo.processInfo.environment
        let lang = environment["LANG"] ?? ""
        if lang.isEmpty || lang == "C" || lang == "POSIX" || lang == "C.UTF-8" || !lang.lowercased().contains("utf") {
            let baseLang = (Locale.current.language.languageCode?.identifier ?? "en").lowercased()
            let resolved: String
            switch baseLang {
            case "zh": resolved = "zh_CN.UTF-8"
            case "ja": resolved = "ja_JP.UTF-8"
            case "ko": resolved = "ko_KR.UTF-8"
            case "de": resolved = "de_DE.UTF-8"
            case "fr": resolved = "fr_FR.UTF-8"
            case "es": resolved = "es_ES.UTF-8"
            case "it": resolved = "it_IT.UTF-8"
            case "nl": resolved = "nl_NL.UTF-8"
            case "pt": resolved = "pt_BR.UTF-8"
            case "ru": resolved = "ru_RU.UTF-8"
            default:   resolved = "en_US.UTF-8"
            }
            environment["LANG"] = resolved
        }
        environment["TERM"] = "xterm-256color"
        // Advertise 24-bit color so TUIs (Claude Code, etc.) emit truecolor instead of
        // downgrading to the muted 256-color cube. The renderer passes truecolor through
        // verbatim, so program output renders exactly as the program intends.
        environment["COLORTERM"] = "truecolor"
        environment["KOUEN_SURFACE"] = id
        if !termProgram.isEmpty {
            environment["TERM_PROGRAM"] = termProgram
            environment["TERM_PROGRAM_VERSION"] = termProgramVersion
        }
        for (key, value) in extraEnvironment { environment[key] = value }
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        let cwdC = strdup(cwd)
        func freeChildStrings() {
            cwdC.map { free($0) }
            argv.forEach { $0.map { free($0) } }
            envp.forEach { $0.map { free($0) } }
        }

        guard let spawned = Self.spawnOnPTY(argv: argv, envp: envp, cwd: cwdC, rows: rows, cols: cols) else {
            freeChildStrings()
            throw PtyError.launchFailed
        }
        freeChildStrings()
        markReviewOutputStart()
        lifecycleLock.lock()
        generation &+= 1
        let gen = generation
        self.master = spawned.master
        self.childPID = spawned.pid
        lifecycleLock.unlock()
        AgentDetector.registerRootPID(spawned.pid, forSurfaceKey: id)
        startReading(fd: spawned.master, generation: gen)
        watchForExit(pid: spawned.pid, generation: gen)
        Self.registerForDescendantTracking(self)
    }

    /// Spawn a shell on a fresh PTY and return its master fd + child pid, or nil on failure.
    /// `argv`/`envp`/`cwd` are built parent-side so the child does only async-signal-safe work
    /// between fork and exec. Darwin uses `forkpty(3)`; Linux opens a master with `posix_openpt`
    /// and forks, having the child make the slave its controlling terminal — the same end state
    /// `forkpty` produces, without depending on `<pty.h>` being in the Glibc module map.
    private static func spawnOnPTY(
        argv: [UnsafeMutablePointer<CChar>?],
        envp: [UnsafeMutablePointer<CChar>?],
        cwd: UnsafeMutablePointer<CChar>?,
        rows: UInt16,
        cols: UInt16
    ) -> (pid: pid_t, master: Int32)? {
        #if canImport(Darwin)
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        var amaster: Int32 = -1
        let closeUpperBound = childFileDescriptorCloseUpperBound()
        let pid = forkpty(&amaster, nil, nil, &ws)
        if pid < 0 { return nil }
        if pid == 0 {
            // Pure C loop (no Swift runtime, allocation, or locks) between fork and exec.
            kouen_close_fds_from(3, closeUpperBound, -1, -1)
            if let cwd { _ = chdir(cwd) }
            execveChild(argv: argv, envp: envp)
            _exit(127)
        }
        _ = kouen_set_cloexec(amaster)
        return (pid, amaster)
        #elseif canImport(Glibc)
        // `posix_openpt`/`grantpt`/`unlockpt`/`ptsname` aren't in Swift's Glibc module, so the C shim
        // opens the master and hands back the slave path. `ptsname` isn't async-signal-safe, so we
        // resolve + copy the path in the parent before forking; the child only `open`s it.
        var slaveBuf = [CChar](repeating: 0, count: 256)
        let master = kouen_open_pty_master(&slaveBuf, slaveBuf.count)
        guard master >= 0 else { return nil }
        _ = kouen_set_cloexec(master)
        let slavePath = strdup(slaveBuf)
        let closeUpperBound = childFileDescriptorCloseUpperBound()
        let pid = fork()
        if pid < 0 { slavePath.map { free($0) }; _ = sysClose(master); return nil }
        if pid == 0 {
            // `slavePath` is parent-allocated so the child only uses async-signal-safe operations
            // before exec. Do not `free` it in the child; `_exit`/`execve` release the process image.
            _ = setsid() // new session so the slave can become our controlling terminal
            let slave = slavePath.map { kouen_open_rdwr($0) } ?? -1
            // Without the slave we have no stdio/controlling terminal — exec'ing the shell here would
            // leave it wired to the inherited master fd and misbehave. Bail instead.
            if slave < 0 { _ = sysClose(master); _exit(127) }
            _ = sysClose(master)
            kouen_close_fds_from(3, closeUpperBound, slave, master)
            _ = kouen_pty_make_controlling(slave)
            _ = kouen_pty_set_winsize(slave, rows, cols)
            _ = dup2(slave, 0)
            _ = dup2(slave, 1)
            _ = dup2(slave, 2)
            if slave > 2 { _ = sysClose(slave) }
            if let cwd { _ = chdir(cwd) }
            execveChild(argv: argv, envp: envp)
            _exit(127)
        }
        slavePath.map { free($0) }
        return (pid, master)
        #else
        return nil
        #endif
    }

    private static func childFileDescriptorCloseUpperBound() -> Int32 {
        #if canImport(Darwin)
        // `sysconf(_SC_OPEN_MAX)` can be 1,048,576 on macOS; looping to it takes >100 ms per spawn.
        // Read the highest actually open descriptor via `proc_pidinfo` before fork and add headroom
        // for concurrent opens, falling back to `getdtablesize()` if the snapshot fails or truncates.
        let tableSize = Int32(max(4, min(getdtablesize(), Int32.max)))
        let needed = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        if needed > 0 {
            let stride = Int32(MemoryLayout<proc_fdinfo>.stride)
            let capBytes = needed + 64 * stride
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(capBytes / stride))
            let actual = fds.withUnsafeMutableBytes { buf in
                proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, buf.baseAddress, Int32(buf.count))
            }
            if actual > 0, actual < capBytes {
                let entryCount = Int(actual / stride)
                var maxFD: Int32 = -1
                for i in 0..<entryCount where fds[i].proc_fd > maxFD {
                    maxFD = fds[i].proc_fd
                }
                let padded = maxFD >= 0 ? Int64(maxFD) + 64 : 256
                return Int32(min(padded, Int64(tableSize)))
            }
        }
        return tableSize
        #elseif canImport(Glibc)
        let raw = sysconf(Int32(_SC_OPEN_MAX))
        guard raw > 0 else { return 1024 }
        return Int32(min(raw, 65_536))
        #else
        return 1024
        #endif
    }

    /// Replace the (just-forked child) process image with the shell. Binds the buffer base addresses
    /// as non-optionals so the call type-checks on Linux, where `execve`'s argv/envp parameters
    /// aren't optional (Darwin coerced them). Async-signal-safe: only buffer-pointer access + execve.
    private static func execveChild(
        argv: [UnsafeMutablePointer<CChar>?],
        envp: [UnsafeMutablePointer<CChar>?]
    ) {
        argv.withUnsafeBufferPointer { argvBuffer in
            envp.withUnsafeBufferPointer { envpBuffer in
                guard let argvBase = argvBuffer.baseAddress, let path = argvBase.pointee,
                      let envpBase = envpBuffer.baseAddress else { return }
                _ = execve(path, argvBase, envpBase)
            }
        }
    }

    public func resize(rows: UInt16, cols: UInt16) {
        // Same TOCTOU shape as write(): snapshot-then-unlocked ioctl can land on a recycled fd if
        // close()/respawn() runs in between (here it would resize a *different* surface's PTY).
        // Dup under the lock so the winsize ioctl can only ever reach this surface's master.
        lifecycleLock.lock()
        let fd = master
        let dupFd = fd >= 0 ? sysDup(fd) : -1
        lifecycleLock.unlock()
        guard dupFd >= 0 else { return }
        defer { sysClose(dupFd) }
        _ = kouen_pty_set_winsize(dupFd, rows, cols)
    }

    public func currentWorkingDirectory() -> String? {
        probeWorkingDirectory()?.cwd
    }

    /// The live child PID (`lifecycleLock`-guarded read). Returns -1 once closed/reaped.
    /// Callers that probed cwd off-lock re-read this at commit time to confirm a respawn
    /// didn't swap the child out from under them (committing the OLD child's cwd for the NEW one).
    public var currentChildPID: pid_t {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }; return childPID
    }

    /// Like `currentWorkingDirectory()`, but also returns the PID the cwd was computed for so the
    /// caller can detect a respawn between the (off-lock) probe and its commit. The PID is the
    /// child generation snapshotted at probe time; `currentChildPID` may differ later.
    ///
    /// Reports the *shell's own* cwd, never a descendant's. A session maps 1:1 to a worktree, so a
    /// transient foreground subprocess that cd's elsewhere (a build copying to /Applications, a
    /// sub-build in /tmp, an agent in a sibling repo) must not hijack the session's displayed
    /// directory — that would make the tab pill, git panel, and file tree jump to the wrong tree.
    public func probeWorkingDirectory() -> (pid: pid_t, cwd: String)? {
        // `childPID` is `lifecycleLock`-guarded (class doc); snapshot it under the lock,
        // then read the cwd OUTSIDE the lock.
        lifecycleLock.lock()
        let pid = childPID
        lifecycleLock.unlock()
        guard pid > 0, let cwd = Self.cwd(for: pid) else { return nil }
        return (pid, cwd)
    }

    /// Returns true when the direct child shell owns the terminal foreground.
    /// When false, a subprocess (e.g. claude, codex) holds the foreground — its CWD
    /// may differ from the shell's, so the lightweight shell-only poll should skip
    /// and let the full tree-walk probe report the correct CWD.
    public func isShellInForeground() -> Bool {
        lifecycleLock.lock()
        let fd = master
        let child = childPID
        lifecycleLock.unlock()
        guard fd >= 0, child > 0 else { return true }
        let fg = tcgetpgrp(fd)
        return fg <= 0 || fg == child
    }

    /// Lightweight CWD probe: reads only the direct child shell's cwd via `proc_pidinfo`.
    /// No process-tree walk — O(1) syscall, suitable for high-frequency polling (~500ms).
    public func probeShellCwd() -> (pid: pid_t, cwd: String)? {
        lifecycleLock.lock()
        let pid = childPID
        lifecycleLock.unlock()
        guard pid > 0, let cwd = Self.cwd(for: pid) else { return nil }
        return (pid, cwd)
    }

    /// CWD of the process currently holding the terminal foreground, when that is NOT the
    /// shell itself. An agent (claude, codex, …) runs as the foreground process group of the
    /// pane; when it `cd`s into its own worktree the shell's own cwd stays put, so this is the
    /// only way to discover the directory the agent actually works in. Used exclusively by
    /// pane creation (`newSplit`) to inherit the agent's worktree/branch — deliberately NOT by
    /// the metadata scan, which keeps the tab pinned to the shell's cwd (see
    /// `probeWorkingDirectory`). Returns nil when the shell owns the foreground, so callers
    /// fall back to the shell cwd.
    public func probeForegroundCwd() -> (pid: pid_t, cwd: String)? {
        lifecycleLock.lock()
        let fd = master
        let child = childPID
        lifecycleLock.unlock()
        guard fd >= 0, child > 0 else { return nil }
        // `tcgetpgrp` returns the foreground process group ID, whose leader's PID equals the
        // group ID — read that leader's cwd directly instead of walking the whole tree.
        let foreground = tcgetpgrp(fd)
        guard foreground > 0, foreground != child, let cwd = Self.cwd(for: foreground) else { return nil }
        return (foreground, cwd)
    }

    /// Name of the process that owns the terminal foreground (`#{pane_current_command}`):
    /// `tcgetpgrp` on the master names the foreground process group, whose leader's PID
    /// equals the group ID. Falls back to the spawned child when the ioctl fails (e.g. no
    /// foreground job yet). Cheap (one ioctl + one name lookup) — safe both in the off-lock
    /// metadata scan and at format-resolve time. Returns the *child* PID alongside so scan
    /// callers can reuse the same respawn-commit guard as `probeWorkingDirectory`.
    public func probeForegroundCommand() -> (pid: pid_t, command: String)? {
        lifecycleLock.lock()
        let fd = master
        let child = childPID
        lifecycleLock.unlock()
        guard fd >= 0, child > 0 else { return nil }
        let foreground = tcgetpgrp(fd)
        guard let name = Self.processName(for: foreground > 0 ? foreground : child) else { return nil }
        return (child, name)
    }

    /// Short process name (comm) for a PID, or nil when it can't be read (exited, denied).
    private static func processName(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        #if canImport(Darwin)
        var buffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #else
        // /proc/<pid>/comm holds the thread name with a trailing newline.
        guard let raw = try? String(contentsOfFile: "/proc/\(pid)/comm", encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
        #endif
    }

    /// The PTY's current size (`TIOCGWINSZ`), for `#{pane_width}`/`#{pane_height}`.
    public func currentSize() -> (rows: Int, cols: Int)? {
        lifecycleLock.lock()
        let fd = master
        lifecycleLock.unlock()
        guard fd >= 0 else { return nil }
        var rows: UInt16 = 0
        var cols: UInt16 = 0
        guard kouen_pty_get_winsize(fd, &rows, &cols) == 0, rows > 0, cols > 0 else { return nil }
        return (Int(rows), Int(cols))
    }

    /// Bytes currently held in the in-memory scrollback ring (`#{history_bytes}`).
    public var historyBytes: Int {
        scrollbackLock.lock(); defer { scrollbackLock.unlock() }
        return scrollbackBytes
    }

    /// After SIGTERM, a child that traps/ignores TERM+HUP never exits, so the `watchForExit`
    /// `waitpid(pid, …, 0)` blocks forever and that thread leaks for the daemon's lifetime
    /// (and accumulates across repeated close/respawn). Escalate to SIGKILL after a grace.
    ///
    /// `dyingGeneration` is the generation the SIGTERM'd child was tagged with — i.e. the value
    /// captured *before* close()/respawn() bumped `generation`. We only deliver SIGKILL when that
    /// child is still the not-yet-reaped one: if `watchForExit` already recorded a reap for that
    /// generation, the PID may have been recycled, so we must not signal it. We consult the
    /// `reapedGenerations` SET — not the single-slot `reapedExit`, which a later generation's reap
    /// overwrites, leaving a stale `dyingGeneration` mismatch that would wrongly fall through to
    /// `kill(pid, …)` on a possibly-recycled PID. `watchForExit` stays the SOLE reaper — we never
    /// `waitpid` here; SIGKILL just unblocks its pending `waitpid(…,0)`, which then returns and
    /// reaps the zombie.
    /// Snapshot the full descendant process tree (walking `ppid`) and merge with
    /// `rememberedDescendants` (token-verified) *before* signaling or closing the PTY master fd,
    /// then send `SIGTERM` bottom-up and arm `SIGKILL` escalation. Catches processes that ignore
    /// `SIGHUP`, start their own session (e.g. Chromium/Playwright, `nohup`, background workers),
    /// or double-forked after being observed by the descendant tracker.
    private func terminateProcessTree(
        rootPID: pid_t,
        dyingGeneration: UInt64,
        remembered: [Int32: ProcessStartToken]
    ) {
        let selfPID = getpid()
        guard rootPID > 1, rootPID != selfPID else { return }
        let snapshot = ProcessScan.ProcessSnapshot.capture()
        let rootStartToken = snapshot.tokens[rootPID] ?? ProcessScan.startToken(for: rootPID)
        var allTargets = snapshot.descendantTreeBottomUp(rootedAt: rootPID)
            .filter { $0.pid > 1 && $0.pid != selfPID && $0.pid != rootPID }
        var seenPIDs = Set(allTargets.map(\.pid)).union([rootPID, selfPID])
        for (pid, token) in remembered where pid > 1 && !seenPIDs.contains(pid) {
            guard snapshot.tokens[pid] == token else { continue }
            for child in snapshot.descendantTreeBottomUp(rootedAt: pid)
                where child.pid > 1 && seenPIDs.insert(child.pid).inserted {
                allTargets.append(child)
            }
            if seenPIDs.insert(pid).inserted {
                allTargets.append((pid: pid, startToken: token))
            }
        }
        for desc in allTargets {
            kill(desc.pid, SIGTERM)
        }
        kill(rootPID, SIGTERM)
        scheduleKillEscalation(
            pid: rootPID,
            rootStartToken: rootStartToken,
            descendants: allTargets,
            dyingGeneration: dyingGeneration
        )
    }

    private func scheduleKillEscalation(
        pid: pid_t,
        rootStartToken: ProcessStartToken?,
        descendants: [(pid: Int32, startToken: ProcessStartToken)],
        dyingGeneration: UInt64
    ) {
        guard pid > 1, pid != getpid() else { return }
        // Mark this generation as having a live escalation BEFORE arming the timer, so the reap
        // bookkeeping won't evict its (eventual) reaped-record out from under the query below.
        lifecycleLock.lock()
        pendingEscalations.insert(dyingGeneration)
        lifecycleLock.unlock()
        Self.killQueue.asyncAfter(deadline: .now() + killGrace) { [weak self] in
            // In the live daemon, `SurfaceRegistry.closeSurfaces` removes the `RealPty` from
            // `sessions` and drops its reference right after calling `close()`. Once the shell
            // exits (e.g. on SIGTERM or PTY master EOF), `watchForExit` returns and `self`
            // deallocates well before `killGrace` elapses. Do NOT bail out when `self == nil` —
            // HUP/TERM-ignoring descendants captured at close time still need SIGKILL escalation.
            let alreadyReaped: Bool
            let checkRootWithTokenOnly: Bool
            if let self {
                self.lifecycleLock.lock()
                alreadyReaped = self.reapedGenerations.contains(dyingGeneration)
                self.pendingEscalations.remove(dyingGeneration)
                self.lifecycleLock.unlock()
                checkRootWithTokenOnly = false
            } else {
                alreadyReaped = true
                checkRootWithTokenOnly = (rootStartToken != nil)
            }

            let selfPID = getpid()
            let rootMaybeAlive = (!alreadyReaped || checkRootWithTokenOnly) && kill(pid, 0) == 0
            let liveDescendants = descendants.filter { $0.pid > 1 && $0.pid != selfPID && kill($0.pid, 0) == 0 }
            guard rootMaybeAlive || !liveDescendants.isEmpty else { return }

            let snapshot = ProcessScan.ProcessSnapshot.capture()
            let rootAliveAndMatches: Bool
            if rootMaybeAlive {
                if let rootStartToken {
                    rootAliveAndMatches = snapshot.tokens[pid] == rootStartToken
                } else {
                    rootAliveAndMatches = !alreadyReaped
                }
            } else {
                rootAliveAndMatches = false
            }

            // Re-scan once at escalation time to catch processes spawned during the grace window:
            // walk under `pid` ONLY while the root shell is still verified live/unreaped (guards
            // against walking children of an unrelated process that recycled `pid`), and also walk
            // under any still-live, start-token-verified captured descendant.
            var escalationTargets: [(pid: Int32, startToken: ProcessStartToken)] = []
            var seenPIDs: Set<Int32> = [pid, selfPID]
            if rootAliveAndMatches {
                for fresh in snapshot.descendantTreeBottomUp(rootedAt: pid)
                    where fresh.pid > 1 && seenPIDs.insert(fresh.pid).inserted {
                    escalationTargets.append(fresh)
                }
            }
            for desc in liveDescendants {
                guard snapshot.tokens[desc.pid] == desc.startToken else { continue }
                for fresh in snapshot.descendantTreeBottomUp(rootedAt: desc.pid)
                    where fresh.pid > 1 && seenPIDs.insert(fresh.pid).inserted {
                    escalationTargets.append(fresh)
                }
                if seenPIDs.insert(desc.pid).inserted {
                    escalationTargets.append(desc)
                }
            }

            // Descendants & remembered orphans (e.g. setsid/double-forked agents & external
            // browsers): escalate to SIGKILL only when the PID is still alive AND its start-time
            // token matches our snapshot (guards against PID reuse).
            for desc in escalationTargets where desc.pid > 1 && desc.pid != selfPID && kill(desc.pid, 0) == 0 {
                guard ProcessScan.startToken(for: desc.pid) == desc.startToken else { continue }
                kill(desc.pid, SIGKILL)
            }

            // Already reaped ⇒ the watcher's waitpid returned and the PID may be recycled — don't
            // signal it. Still unreaped but the process is gone (kill(pid,0)!=0) ⇒ nothing to do.
            guard rootAliveAndMatches, kill(pid, 0) == 0 else { return }
            if let rootStartToken, let current = ProcessScan.startToken(for: pid), current != rootStartToken {
                return
            }
            kill(pid, SIGKILL)
        }
    }

    public func close() {
        lifecycleLock.lock()
        guard !isClosed else {
            lifecycleLock.unlock()
            return
        }
        isClosed = true
        let dyingGeneration = generation
        generation &+= 1
        let pid = childPID
        let source = readSource
        let fd = master
        let remembered = rememberedDescendants
        rememberedDescendants.removeAll()
        readSource = nil
        master = -1
        childPID = -1
        lifecycleLock.unlock()

        Self.unregisterFromDescendantTracking(self)
        AgentDetector.unregisterRootPID(forSurfaceKey: id)
        if pid > 0 {
            terminateProcessTree(rootPID: pid, dyingGeneration: dyingGeneration, remembered: remembered)
        }
        if let source {
            source.cancel()
        } else if fd >= 0 {
            sysClose(fd)
        }
    }

    deinit {
        // Backstop: if a surface is dropped without an explicit close() (e.g. a
        // dictionary entry overwritten), reap the child + fd so we never leak a
        // zombie. close() is idempotent via the isClosed guard.
        close()
    }

    public var scrollbackByteCount: Int {
        scrollbackLock.lock()
        defer { scrollbackLock.unlock() }
        return scrollbackBytes
    }

    /// Synchronously persist any buffered scrollback. Called on graceful daemon shutdown so the
    /// last debounce window isn't lost. No-op when the surface isn't persisted.
    public func flushScrollback() {
        scrollbackFile?.flush()
    }

    /// Permanently delete this surface's persisted scrollback — called when the surface leaves the
    /// layout for good, so the file can't linger or be resurrected by a late flush.
    public func deletePersistedScrollback() {
        scrollbackFile?.delete()
    }

    /// The retained PTY output bytes (whole history, or the last ~16 KiB) as raw `Data`.
    private func scrollbackData(includeHistory: Bool) -> Data {
        scrollbackLock.lock()
        defer { scrollbackLock.unlock() }
        // Only the live entries (from `scrollbackHead`): the dead prefix is evicted scrollback.
        let live = scrollback[scrollbackHead...]
        if includeHistory {
            return live.reduce(into: Data()) { $0.append($1.data) }
        }
        // Tail roughly the last 16 KiB.
        var tail = Data()
        for entry in live.reversed() {
            tail.insert(contentsOf: entry.data, at: 0)
            if tail.count >= 16 * 1024 { break }
        }
        return tail
    }

    public func captureScrollback(includeHistory: Bool) -> String {
        // Lossy decode: scrollback is stored as raw read chunks, and ring eviction can drop a
        // whole entry mid-UTF-8-sequence, so a strict `String(data:encoding:.utf8)` would return
        // nil → "" and silently blank the user's whole history. Replacement chars at a seam are
        // far better than losing everything.
        String(decoding: scrollbackData(includeHistory: includeHistory), as: UTF8.self)
    }

    /// The PTY's current geometry (`TIOCGWINSZ`), so grid capture reconstructs at the same
    /// width the program is drawing to. Falls back to 80×24 when the fd is gone.
    private func currentWinsize() -> (cols: Int, rows: Int) {
        lifecycleLock.lock()
        let fd = master
        lifecycleLock.unlock()
        var probedRows: UInt16 = 0
        var probedCols: UInt16 = 0
        if fd >= 0, kouen_pty_get_winsize(fd, &probedRows, &probedCols) == 0, probedCols > 0, probedRows > 0 {
            return (Int(probedCols), Int(probedRows))
        }
        return (80, 24)
    }

    /// `capture-pane` plain text via grid reconstruction: feed the retained output bytes
    /// through a headless emulator at the pane's current width, then read the on-screen
    /// lines. Unlike the raw byte-stream strip this reflects cursor moves / overwrites /
    /// clears (the actual screen, like tmux). `joinWrapped` (`-J`) joins soft-wrapped rows
    /// into their logical line. `-S`/`-E` slice the resulting lines (negative = from bottom).
    public func captureGrid(start: Int?, end: Int?, joinWrapped: Bool) -> String {
        let size = currentWinsize()
        guard let term = KouenGridTerminal(cols: size.cols, rows: size.rows) else { return "" }
        // Retain enough history that even a long scrollback reconstructs fully.
        term.maxScrollbackLines = 100_000
        term.feed(scrollbackData(includeHistory: true))
        var lines = term.captureLines(joinWrapped: joinWrapped)
        // Drop the empty rows below the last content (tmux trims the blank tail).
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        let count = lines.count
        guard count > 0 else { return "" }
        func resolve(_ value: Int?, fallback: Int) -> Int {
            guard let value else { return fallback }
            return value < 0 ? max(0, count + value) : min(value, count - 1)
        }
        let lo = resolve(start, fallback: 0)
        let hi = resolve(end, fallback: count - 1)
        guard lo <= hi else { return "" }
        return lines[lo ... hi].joined(separator: "\n")
    }

    /// P34 F3 (`kouenGetLastBlock`/`kouenGetBlock`): a command block reconstructed the same
    /// way `captureGrid` reconstructs the grid — replay retained scrollback bytes (which already
    /// contain the original OSC 133 `C`/`D` sequences) through a fresh emulator, then read its
    /// block store. Nil `id` = the most recently *finished* block. A still-running block (no `D`
    /// yet) is not returned even by exact id — there's no output range to read yet.
    public func block(id: Int?) -> BlockSummary? {
        let size = currentWinsize()
        guard let term = KouenGridTerminal(cols: size.cols, rows: size.rows) else { return nil }
        term.maxScrollbackLines = 100_000
        term.feed(scrollbackData(includeHistory: true))
        let block: TerminalBlock?
        if let id {
            block = term.block(id: id)
        } else {
            block = term.lastBlock
        }
        guard let block, let end = block.outputEndLine else { return nil }
        let output = term.captureLines(fromLine: block.outputStartLine, toLine: end).joined(separator: "\n")
        return BlockSummary(
            id: block.id, command: block.command, output: output,
            exitCode: block.exitCode, startedAt: block.startedAt, finishedAt: block.finishedAt
        )
    }

    /// `capture-pane -S <start> -E <end> -p`: ANSI-stripped display lines in the
    /// given range. Negative indices count back from the last line (tmux semantics);
    /// nil start = first line, nil end = last line.
    public func captureRange(start: Int?, end: Int?, escapeSequences: Bool = false) -> String {
        // `-e` (escapeSequences) keeps SGR/escapes; the default strips to plain text.
        let raw = captureScrollback(includeHistory: true)
        let text = escapeSequences ? raw : Self.stripANSI(raw)
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let count = lines.count
        guard count > 0 else { return "" }
        func resolve(_ value: Int?, fallback: Int) -> Int {
            guard let value else { return fallback }
            return value < 0 ? max(0, count + value) : min(value, count - 1)
        }
        let lo = resolve(start, fallback: 0)
        let hi = resolve(end, fallback: count - 1)
        guard lo <= hi else { return "" }
        return lines[lo ... hi].joined(separator: "\n")
    }

    /// Strip CSI/OSC escape sequences and stray control bytes (keeping `\n`/`\t`)
    /// so captured scrollback is plain text.
    static func stripANSI(_ input: String) -> String {
        var out = String()
        out.reserveCapacity(input.count)
        let buffer = Array(input.unicodeScalars)
        var i = 0
        while i < buffer.count {
            let scalar = buffer[i]
            if scalar == "\u{1b}" { // ESC
                let next = i + 1 < buffer.count ? buffer[i + 1] : nil
                if next == "[" { // CSI … final byte 0x40–0x7e
                    i += 2
                    while i < buffer.count, !(buffer[i].value >= 0x40 && buffer[i].value <= 0x7e) { i += 1 }
                    i += 1
                    continue
                } else if next == "]" { // OSC … terminated by BEL or ESC \
                    i += 2
                    while i < buffer.count {
                        if buffer[i] == "\u{07}" { i += 1; break }
                        if buffer[i] == "\u{1b}", i + 1 < buffer.count, buffer[i + 1] == "\\" { i += 2; break }
                        i += 1
                    }
                    continue
                } else {
                    i += 2 // ESC + one byte (e.g. charset select)
                    continue
                }
            }
            if scalar.value < 0x20, scalar != "\n", scalar != "\t" { i += 1; continue }
            out.unicodeScalars.append(scalar)
            i += 1
        }
        return out
    }

    public func replay(fromSequence: UInt64?) -> String {
        scrollbackLock.lock()
        let live = scrollback[scrollbackHead...] // skip the evicted dead prefix
        let segments = live.map { ScrollbackReplaySegment(sequence: $0.sequence, data: $0.data) }
        scrollbackLock.unlock()
        let combined = Self.replayData(from: segments, fromSequence: fromSequence)
        // Lossy decode — a UTF-8 sequence split across the replay boundary (or an evicted entry)
        // must not blank the entire reattach replay. See `captureScrollback`.
        return String(decoding: combined, as: UTF8.self)
    }

    /// Replay text PLUS the sequence one past the last replayed byte (`nextSequence` at the
    /// snapshot instant). A client that subscribed BEFORE calling this can use `endSequence` to
    /// dedupe its buffered live frames — any frame whose sequence is `< endSequence` is already
    /// inside this replay, closing the replay→subscribe gap without double-delivering the overlap.
    /// Captured under the same lock as the snapshot so the boundary is exact (a chunk is appended
    /// atomically, so `endSequence` always lands on a chunk boundary).
    public func replayWithEndSequence(fromSequence: UInt64?) -> (text: String, endSequence: UInt64) {
        scrollbackLock.lock()
        let live = scrollback[scrollbackHead...] // skip the evicted dead prefix
        let segments = live.map { ScrollbackReplaySegment(sequence: $0.sequence, data: $0.data) }
        let endSequence = nextSequence
        scrollbackLock.unlock()
        let combined = Self.replayData(from: segments, fromSequence: fromSequence)
        return (String(decoding: combined, as: UTF8.self), endSequence)
    }

    static func replayData(from segments: [ScrollbackReplaySegment], fromSequence: UInt64?) -> Data {
        guard let fromSequence else {
            return segments.reduce(into: Data()) { output, segment in output.append(segment.data) }
        }
        return segments.reduce(into: Data()) { output, segment in
            let count = UInt64(segment.data.count)
            let end = segment.sequence &+ count
            guard fromSequence < end else { return }
            if fromSequence > segment.sequence {
                let offset = Int(fromSequence - segment.sequence)
                output.append(contentsOf: segment.data.dropFirst(offset))
            } else {
                output.append(segment.data)
            }
        }
    }

    public func subscribe(_ handler: @escaping (Data, UInt64) -> Void) -> UUID {
        let token = UUID()
        subscribersLock.lock()
        subscribers[token] = handler
        subscriberSnapshot = Array(subscribers.values)
        subscribersLock.unlock()
        return token
    }

    public func cancelSubscription(token: UUID? = nil) {
        subscribersLock.lock()
        if let token { subscribers.removeValue(forKey: token) } else { subscribers.removeAll() }
        subscriberSnapshot = Array(subscribers.values)
        subscribersLock.unlock()
    }

    /// Inject daemon-originated bytes into this surface's output stream. They flow through
    /// the same path as PTY reads (`handleOutput`: scrollback ring + persisted file +
    /// subscriber fan-out), so they render in every attached client and replay on reattach
    /// exactly like real shell output. Hopped onto `readQueue` — the queue every read
    /// wakeup runs on — so the injection serializes against live chunks instead of tearing
    /// one, and `handleOutput`'s queue-confined state stays confined. Used for the one-shot
    /// first-run / post-update banner.
    public func injectSyntheticOutput(_ data: Data) {
        guard !data.isEmpty else { return }
        readQueue.async { [weak self] in self?.handleOutput(data) }
    }


    private func startReading(fd: Int32, generation gen: UInt64) {
        guard fd >= 0 else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: readQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // One read per wakeup into the reused `readBuffer` (no per-wakeup allocation). A macOS
            // PTY hands out ~1 KiB per read regardless of buffer size, and a read-ahead loop does
            // NOT help: the writer is paced by our reads, so right after we drain a segment the
            // buffer is empty (FIONREAD == 0) — there is nothing accumulated to coalesce (measured).
            let n = self.readBuffer.withUnsafeMutableBufferPointer { ptr -> Int in
                sysRead(fd, ptr.baseAddress, ptr.count)
            }
            if n <= 0 {
                // EOF / error: the shell for this generation ended.
                self.childEnded(generation: gen)
                return
            }
            let data = Data(self.readBuffer.prefix(n))
            self.handleOutput(data)
        }
        source.setCancelHandler {
            sysClose(fd)
        }
        // Install only if we're still the current generation; a concurrent
        // respawn/close may have already advanced past us, in which case cancel
        // (which closes fd) rather than leaking a live source on a dead surface.
        lifecycleLock.lock()
        if generation == gen, !isClosed {
            readSource = source
            lifecycleLock.unlock()
            source.resume()
        } else {
            lifecycleLock.unlock()
            source.cancel()
        }
    }

    @discardableResult
    func appendScrollback(_ data: Data) -> UInt64 {
        scrollbackLock.lock()
        let sequence = nextSequence
        nextSequence &+= UInt64(data.count)
        scrollback.append(ScrollbackEntry(sequence: sequence, data: data))
        scrollbackBytes += data.count
        while scrollbackBytes > maxScrollbackBytes, scrollbackHead < scrollback.count {
            scrollbackBytes -= scrollback[scrollbackHead].data.count
            scrollback[scrollbackHead].data = Data()
            scrollbackHead += 1
        }
        // Physically drop the dead prefix in one batched O(n) shift once it's large — bounding
        // the backing array's growth while keeping per-eviction cost ≈O(1) amortized.
        if scrollbackHead > 2048 {
            scrollback.removeFirst(scrollbackHead)
            scrollbackHead = 0
        }
        scrollbackLock.unlock()
        return sequence
    }

    var retainedScrollbackBytesForTesting: Int {
        scrollbackLock.lock(); defer { scrollbackLock.unlock() }
        return scrollback.reduce(0) { $0 + $1.data.count }
    }

    private func handleOutput(_ data: Data) {
        let sequence = appendScrollback(data)

        // Persist the same bytes off the read hot path (debounced inside `ScrollbackFile`), so the
        // history survives a daemon restart. No-op when the surface isn't persisted.
        scrollbackFile?.append(data)

        // Throttle activity recording off the per-chunk hot path. A flood fires `handleOutput`
        // tens of thousands of times a second; `recordActivity` (a `Date()` + two locks + two
        // string-keyed dictionary writes) only needs coarse granularity — it sets the "working"
        // edge (caught on the first chunk of a burst) and a "recent enough" timestamp for the
        // ~1.5s agent scanner. Recording it at most every 50 ms keeps the semantics while removing
        // it from ~99% of chunks under load. Sparse interactive output (gaps > 50 ms) still records
        // every chunk. `lastActivityRecordUptime` is `readQueue`-confined like `handleOutput`.
        let nowUptime = DispatchTime.now().uptimeNanoseconds
        if nowUptime &- lastActivityRecordUptime >= 50_000_000 {
            lastActivityRecordUptime = nowUptime
            AgentDetector.recordActivity(forSurfaceKey: id)
        }
        scanForAgentStatusOSC(data)
        onOutput?(data)

        // Fan out on the delivery queue (off the read loop). `data`/`sequence` are values; capture
        // self weakly so a teardown mid-flight just no-ops. The snapshot is taken at delivery time
        // so a just-cancelled subscriber drops out. Every subscriber handler is non-blocking — the
        // `DaemonServer` client hands each chunk to its own write-backlog-capped queue, and the
        // `pipe-pane` tee hands off to its own bounded writer queue — so a backed-up consumer can
        // neither stall PTY reads nor let this fan-out queue grow without bound. A single serial
        // fan-out queue is also what guarantees in-order delivery — do not special-case "one
        // subscriber" to deliver inline on the read loop: a chunk delivered inline could overtake a
        // prior chunk still queued here when the subscriber count changes, reordering output.
        deliveryQueue.async { [weak self] in
            guard let self else { return }
            self.subscribersLock.lock()
            let handlers = self.subscriberSnapshot
            self.subscribersLock.unlock()
            for handler in handlers { handler(data, sequence) }
        }
    }

    /// Detects Kouen's OSC 26 agent-status sequence (`ESC ] 26 ; <payload> (BEL|ESC \)`)
    /// directly in the daemon, independent of any GUI attachment. Today this sequence is only
    /// parsed client-side (`TerminalEmulator.handleAgentStatus`, driving the GUI's own
    /// approval-bar UI) — a headless/ghost surface (`.createSurface` with no
    /// Workspace/Tab) has no `TerminalHostView` to run that parse in, so without this the
    /// daemon's own `AgentDetector` state (what `.listAgents`/fleet tooling reads) would never
    /// reflect an OSC-26-reported status for a headless worker. `readQueue`-confined, like
    /// `handleOutput` itself.
    ///
    /// Only `identity`/`status` are applied here. The payload's `task_id`/`summary` fields
    /// are intentionally NOT parsed yet:
    /// there is nothing binding a task_id to this surface,
    /// so validating a `task_id` here would be dead security theater with nothing real to check
    /// against. Add that once the binding exists — don't trust a bare `task_id` from a worker's
    /// own stdout as authoritative even then.
    private func scanForAgentStatusOSC(_ chunk: Data) {
        if oscScanBuffer.isEmpty && !chunk.contains(0x1b) {
            return
        }
        oscScanBuffer.append(chunk)
        if oscScanBuffer.count > Self.oscScanBufferCap {
            oscScanBuffer.removeFirst(oscScanBuffer.count - Self.oscScanBufferCap)
        }
        while let markerRange = oscScanBuffer.range(of: Self.oscAgentStatusMarker) {
            guard let terminatorIndex = Self.findOSCTerminator(in: oscScanBuffer, from: markerRange.upperBound) else {
                // Incomplete sequence (split across PTY read chunks) — drop everything before
                // the marker (already scanned) and wait for more bytes.
                oscScanBuffer.removeSubrange(oscScanBuffer.startIndex..<markerRange.lowerBound)
                return
            }
            let payload = oscScanBuffer.subdata(in: markerRange.upperBound..<terminatorIndex.payloadEnd)
            if let payloadString = String(data: payload, encoding: .utf8) {
                applyAgentStatusPayload(payloadString)
            }
            oscScanBuffer.removeSubrange(oscScanBuffer.startIndex..<terminatorIndex.consumedEnd)
        }
        while let markerRange = oscScanBuffer.range(of: Self.osc94Marker) {
            guard let terminatorIndex = Self.findOSCTerminator(in: oscScanBuffer, from: markerRange.upperBound) else {
                oscScanBuffer.removeSubrange(oscScanBuffer.startIndex..<markerRange.lowerBound)
                return
            }
            let payload = oscScanBuffer.subdata(in: markerRange.upperBound..<terminatorIndex.payloadEnd)
            if let payloadString = String(data: payload, encoding: .utf8) {
                applyOSC94Payload(payloadString)
            }
            oscScanBuffer.removeSubrange(oscScanBuffer.startIndex..<terminatorIndex.consumedEnd)
        }
        // If buffer has no ESC byte, no future marker can start before a new ESC
        if let lastEsc = oscScanBuffer.lastIndex(of: 0x1b) {
            if lastEsc > oscScanBuffer.startIndex {
                oscScanBuffer.removeSubrange(oscScanBuffer.startIndex..<lastEsc)
            }
        } else {
            oscScanBuffer.removeAll(keepingCapacity: true)
        }
    }

    private func applyOSC94Payload(_ payload: String) {
        let parts = payload.split(separator: ";")
        guard let stateStr = parts.first, let state = Int(stateStr) else { return }
        let resolvedActivity: AgentActivity
        switch state {
        case 1: resolvedActivity = .working
        case 2: resolvedActivity = .errored
        case 3, 4: resolvedActivity = .awaiting
        default: resolvedActivity = .idle
        }
        AgentDetector.setActivity(resolvedActivity, kind: nil, forSurfaceKey: id)
    }

    private struct OSCTerminatorMatch { let payloadEnd: Data.Index; let consumedEnd: Data.Index }

    /// Finds the end of an OSC sequence starting at `start`: `BEL` (0x07) or `ESC \` (0x1b 0x5c).
    private static func findOSCTerminator(in buffer: Data, from start: Data.Index) -> OSCTerminatorMatch? {
        var i = start
        while i < buffer.endIndex {
            if buffer[i] == 0x07 {
                return OSCTerminatorMatch(payloadEnd: i, consumedEnd: buffer.index(after: i))
            }
            let next = buffer.index(after: i)
            if buffer[i] == 0x1b, next < buffer.endIndex, buffer[next] == 0x5c {
                return OSCTerminatorMatch(payloadEnd: i, consumedEnd: buffer.index(after: next))
            }
            i = next
        }
        return nil
    }

    /// Same `identity=<kind>;status=<activity>` grammar as `TerminalEmulator.handleAgentStatus`
    /// (the GUI-side parser) — kept as an independent implementation rather than shared code
    /// because this one runs on raw pre-emulation `Data` and writes straight into this daemon
    /// process's own `AgentDetector` copy, whereas the GUI's parse only drives its own local
    /// approval-bar UI in a separate process (see `AgentDetector`'s doc comment on why the two
    /// processes each hold an independent copy of that static state).
    private func applyAgentStatusPayload(_ payload: String) {
        var identityRaw: String?
        var status: String?
        for pair in payload.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "identity": identityRaw = kv[1]
            case "status": status = kv[1]
            default: break
            }
        }
        guard let status else { return }
        let resolvedActivity = AgentActivity(rawValue: status == "waiting_input" ? "awaiting" : status) ?? .idle
        let kind = identityRaw.flatMap { AgentKind(rawValue: $0) }
        AgentDetector.setActivity(resolvedActivity, kind: kind, forSurfaceKey: id)
        AgentScanner.shared.nudgeScan()
    }

    private func watchForExit(pid: pid_t, generation gen: UInt64) {
        // A dedicated thread, not the global pool: this waitpid blocks for the child's whole
        // lifetime, so one pool worker per live pane exhausted GCD's 64-thread limit and stalled
        // every other global-queue job in the daemon.
        let watcher = Thread { [weak self] in
            guard let self, pid > 0 else { return }
            var status: Int32 = 0
            let reaped = waitpid(pid, &status, 0)
            let decoded = reaped == pid ? Self.decodeWaitStatus(status) : nil
            // Record before calling childEnded: when the EOF path wins the isClosed race it
            // can't reap the zombie (this blocked waitpid claims it) — it polls for this
            // generation-tagged record instead, so the real status still reaches onExit.
            self.lifecycleLock.lock()
            self.reapedExit = (gen, decoded)
            self.recordReapedGenerationLocked(gen)
            self.lifecycleLock.unlock()
            self.childEnded(generation: gen, exitStatus: decoded)
        }
        watcher.name = "kouen.pty.waitpid"
        watcher.stackSize = 64 * 1024
        watcher.start()
    }

    /// Mark `gen`'s child as reaped (its `waitpid` watcher returned), pruning to a bound. Caller
    /// holds `lifecycleLock`. Generations are monotonic and only those with a live kill-escalation
    /// timer are queried, so evicting the lowest entries over the cap is always safe.
    private func recordReapedGenerationLocked(_ gen: UInt64) {
        reapedGenerations.insert(gen)
        // Evict the lowest generation that has NO pending escalation. A generation whose SIGKILL
        // escalation is still armed must stay queryable until that timer fires, even if ≥cap newer
        // reaps land inside its 2.5s grace — otherwise the escalation would read "not reaped" and
        // signal a recycled PID. Protected entries are few (bounded by live escalations), so the
        // set stays small; once an escalation fires its generation becomes evictable again.
        while reapedGenerations.count > Self.maxReapedGenerationsTracked,
              let lowest = reapedGenerations.subtracting(pendingEscalations).min() {
            reapedGenerations.remove(lowest)
        }
    }

    /// Decode a `waitpid` status by hand (the C macros aren't imported into Swift):
    /// exited → its exit code; signalled → 128 + signo, the shell convention; stopped → nil.
    private static func decodeWaitStatus(_ status: Int32) -> Int32? {
        if (status & 0x7F) == 0 { return (status >> 8) & 0xFF } // WIFEXITED → WEXITSTATUS
        if (status & 0x7F) != 0x7F { return 128 + (status & 0x7F) } // WIFSIGNALED → 128 + WTERMSIG
        return nil
    }

    /// Called when a child for generation `gen` ends (read EOF or `waitpid`
    /// returning). Tears down + fires `onExit` exactly once, and only if `gen` is
    /// still current — a respawn/close that advanced the generation means this is a
    /// superseded child whose death must NOT touch the live one. The EOF path and
    /// the `waitpid` path both call this; the `isClosed` guard makes the second a
    /// no-op so `onExit` fires once.
    private func childEnded(generation gen: UInt64, exitStatus: Int32? = nil) {
        lifecycleLock.lock()
        guard generation == gen, !isClosed else {
            lifecycleLock.unlock()
            return
        }
        isClosed = true
        generation &+= 1
        let source = readSource
        let fd = master
        let pid = childPID
        rememberedDescendants.removeAll()
        readSource = nil
        master = -1
        childPID = -1
        lifecycleLock.unlock()
        Self.unregisterFromDescendantTracking(self)

        // The read loop's EOF usually wins the race against the `waitpid` watcher, so an
        // EOF-path call carries no status — and it cannot reap the zombie itself, because the
        // watcher's blocked `waitpid` claims it. Poll briefly for the watcher's recorded
        // status (generation-tagged so a respawned child never reads its predecessor's), with
        // a direct WNOHANG attempt in case this path got here before the watcher even ran.
        // Bounded: the child is already dead, so this resolves in a few milliseconds; the
        // deadline only guards pathological cases. Best-effort — nil if it never resolves.
        var exitStatus = exitStatus
        if exitStatus == nil, pid > 0 {
            var status: Int32 = 0
            let deadline = DispatchTime.now() + .milliseconds(500)
            while DispatchTime.now() < deadline {
                lifecycleLock.lock()
                let recorded = reapedExit
                lifecycleLock.unlock()
                if let recorded, recorded.generation == gen {
                    exitStatus = recorded.status
                    break
                }
                if waitpid(pid, &status, WNOHANG) == pid {
                    exitStatus = Self.decodeWaitStatus(status)
                    break
                }
                usleep(5_000)
            }
        }

        AgentDetector.unregisterRootPID(forSurfaceKey: id)
        if let source {
            source.cancel()
        } else if fd >= 0 {
            sysClose(fd)
        }
        onExit?(exitStatus)
    }

    private static func cwd(for pid: pid_t) -> String? {
        #if canImport(Darwin)
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let bytes = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size)
        guard bytes == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { rawBuffer -> String in
            let charPointer = rawBuffer.baseAddress!.assumingMemoryBound(to: CChar.self)
            return decodeBoundedCString(charPointer, capacity: rawBuffer.count)
        }
        #else
        // /proc/<pid>/cwd is a symlink to the process's working directory. readlink doesn't
        // NUL-terminate, so decode exactly the `len` bytes it wrote.
        var buffer = [CChar](repeating: 0, count: 4096)
        let len = readlink("/proc/\(pid)/cwd", &buffer, buffer.count - 1)
        guard len > 0 else { return nil }
        return String(decoding: buffer[0 ..< len].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #endif
    }
}
