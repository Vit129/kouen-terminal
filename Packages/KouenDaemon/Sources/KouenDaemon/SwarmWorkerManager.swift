import Foundation
import KouenCore
import KouenIPC

/// One request to spawn a fleet worker. `initialCommand` means different things per lane:
/// Lane A (`.structured`): the actual prompt sent to `ClaudeCodeHarness.start`.
/// Lane B (`.pty`): the shell command typed into the freshly created surface to launch the
/// agent CLI (e.g. `"codex\n"`) — NOT a user prompt. A caller sends the real user prompt
/// afterward via `SwarmWorkerManager.send`, exactly like the existing interactive
/// `kouenSpawnAgent`/`kouenSpawnWorker` MCP tools already separate "launch the agent" from
/// "type a prompt into it".
public struct SwarmSpawnSpec: Sendable {
    public var lane: SwarmLane
    public var agentKind: AgentKind
    public var cwd: String?
    public var initialCommand: String
    public var role: String?
    public var profile: AgentExecutionProfile

    public init(
        lane: SwarmLane,
        agentKind: AgentKind,
        cwd: String? = nil,
        initialCommand: String,
        role: String? = nil,
        profile: AgentExecutionProfile = .edit
    ) {
        self.lane = lane
        self.agentKind = agentKind
        self.cwd = cwd
        self.initialCommand = initialCommand
        self.role = role
        self.profile = profile
    }
}

/// Fleet-lifecycle wrapper over both worker lanes, reporting into one shared `SwarmDAGStore`.
/// Every daemon-process side effect (creating a PTY surface, typing into one, running the
/// Claude harness) is injected as a closure rather than this type holding a direct reference
/// to `SurfaceRegistry`/`ClaudeCodeHarness` — keeps this type trivially unit-testable with
/// fake closures instead of a real PTY/subprocess, and keeps it decoupled from exactly how
/// the daemon wires those dependencies (`DaemonServer` does that wiring separately).
public actor SwarmWorkerManager {
    public typealias CreatePTYSurface = @Sendable (_ cwd: String?) -> String?
    public typealias SendToSurface = @Sendable (_ surfaceID: String, _ text: String) -> Void
    public typealias CloseSurface = @Sendable (_ surfaceID: String) -> Void
    public typealias WaitForSurfaceReady = @Sendable (_ surfaceID: String, _ agentKind: AgentKind, _ timeout: Duration) async -> Bool
    public typealias StartHarnessRun = @Sendable (
        _ id: UUID,
        _ agentKind: AgentKind,
        _ prompt: String,
        _ cwd: String,
        _ profile: AgentExecutionProfile,
        _ resumeSessionID: UUID?
    ) async -> ClaudeCodeHarness.RunSummary
    public typealias CancelHarnessRun = @Sendable (_ id: UUID) async -> Bool
    /// Polled after a Lane A spawn to sync the DAG node's status once the run actually
    /// finishes — `startHarnessRun`/`ClaudeCodeHarness.start()` return as soon as the process
    /// *launches*, not when it completes (that contract is shared with `kouenCCRun`/
    /// `kouenCCStatus`'s own poll-based usage, so it can't change here). Without this, a fleet
    /// node sits at `.working` forever even after the real subprocess exits — a real bug found
    /// during this feature's first live-daemon check (2026-09-14), not a hypothetical.
    public typealias GetHarnessRun = @Sendable (_ id: UUID) async -> ClaudeCodeHarness.RunSummary?

    private let dagStore: SwarmDAGStore
    private let createPTYSurface: CreatePTYSurface
    private let sendToSurface: SendToSurface
    private let closeSurface: CloseSurface
    private let waitForSurfaceReady: WaitForSurfaceReady
    private let startHarnessRun: StartHarnessRun
    private let cancelHarnessRun: CancelHarnessRun
    private let getHarnessRun: GetHarnessRun
    private let laneBReadinessTimeout: Duration
    /// Hard ceiling on a Lane A run's wall-clock time before it's treated as dead. Found
    /// necessary live (2026-09-14): a real headless `copilot` invocation hung indefinitely
    /// mid-run — reproduced 3× outside Kouen entirely (with/without `--session-id`,
    /// with/without stdin redirected), so this is the external CLI's own flakiness, not a
    /// Kouen bug — but a fleet has no way to notice or recover from it without a timeout
    /// here. Generous on purpose (180s default): a real multi-tool agent turn can
    /// legitimately run for minutes; this is a dead-process backstop, not a responsiveness
    /// target. Injectable (not a hardcoded constant) so tests can verify the timeout path
    /// itself without a real 180s wait.
    private let harnessRunTimeout: Duration
    private struct LaneATask {
        var runID: UUID
        let agentKind: AgentKind
        let cwd: String
        let profile: AgentExecutionProfile
    }

    /// Lane B (interactive/PTY): maps task ID -> terminal surface ID where the agent process runs.
    private var surfaceByTask: [UUID: String] = [:]

    /// Lane A (headless/structured): maps task ID -> current run ID, agent kind, and working directory
    /// used to resume follow-up turns via CLI session continuity.
    private var laneAByTask: [UUID: LaneATask] = [:]

    public init(
        dagStore: SwarmDAGStore,
        createPTYSurface: @escaping CreatePTYSurface,
        sendToSurface: @escaping SendToSurface,
        closeSurface: @escaping CloseSurface,
        waitForSurfaceReady: @escaping WaitForSurfaceReady = { _, _, _ in true },
        startHarnessRun: @escaping StartHarnessRun,
        cancelHarnessRun: @escaping CancelHarnessRun,
        getHarnessRun: @escaping GetHarnessRun,
        harnessRunTimeout: Duration = .seconds(180),
        laneBReadinessTimeout: Duration = .seconds(15)
    ) {
        self.dagStore = dagStore
        self.createPTYSurface = createPTYSurface
        self.sendToSurface = sendToSurface
        self.closeSurface = closeSurface
        self.waitForSurfaceReady = waitForSurfaceReady
        self.startHarnessRun = startHarnessRun
        self.cancelHarnessRun = cancelHarnessRun
        self.getHarnessRun = getHarnessRun
        self.harnessRunTimeout = harnessRunTimeout
        self.laneBReadinessTimeout = laneBReadinessTimeout
    }

    /// Spawns a new fleet worker and records it in the DAG store. `id` is a fresh UUID
    /// generated here (never caller-supplied) — this is the node's identity for every
    /// future `send`/`terminate`/DAG lookup.
    @discardableResult
    public func spawn(_ spec: SwarmSpawnSpec) async -> SwarmTaskNode {
        let id = UUID()
        switch spec.lane {
        case .structured:
            let cwd = spec.cwd ?? FileManager.default.currentDirectoryPath
            laneAByTask[id] = LaneATask(runID: id, agentKind: spec.agentKind, cwd: cwd, profile: spec.profile)
            let node = SwarmTaskNode(id: id, lane: .structured, agentKind: spec.agentKind, role: spec.role, status: .working)
            await dagStore.recordSpawn(node)
            let summary = await startHarnessRun(id, spec.agentKind, spec.initialCommand, cwd, spec.profile, nil)
            if summary.state != .running {
                let status: SwarmTaskStatus
                switch summary.state {
                case .succeeded: status = .succeeded
                case .failed: status = .failed
                case .cancelled: status = .cancelled
                case .running: status = .working // unreachable
                }
                if status == .failed || status == .cancelled {
                    laneAByTask.removeValue(forKey: id)
                }
                let text = summary.resultText ?? summary.lastAssistantText
                    ?? (status == .failed ? "failed to launch" : nil)
                await dagStore.updateStatus(id, status: status, summary: text)
                var finishedNode = node
                finishedNode.status = status
                finishedNode.summary = text
                return finishedNode
            }
            pollForCompletion(taskID: id, runID: id)
            return node
        case .pty:
            guard let surfaceID = createPTYSurface(spec.cwd) else {
                let failedNode = SwarmTaskNode(
                    id: id, lane: .pty, agentKind: spec.agentKind, role: spec.role,
                    status: .failed, summary: "failed to create PTY surface"
                )
                await dagStore.recordSpawn(failedNode)
                return failedNode
            }
            surfaceByTask[id] = surfaceID
            if let launchCommand = AgentLaunchCommands.launch(for: spec.agentKind) {
                let spawningNode = SwarmTaskNode(
                    id: id, lane: .pty, agentKind: spec.agentKind, role: spec.role,
                    status: .spawning, surfaceID: surfaceID
                )
                await dagStore.recordSpawn(spawningNode)
                let launchLine = launchCommand.hasSuffix("\n") ? launchCommand : launchCommand + "\n"
                sendToSurface(surfaceID, launchLine)

                let ready = await waitForSurfaceReady(surfaceID, spec.agentKind, laneBReadinessTimeout)
                if ready {
                    if !spec.initialCommand.isEmpty {
                        let promptLine = spec.initialCommand.hasSuffix("\n") ? spec.initialCommand : spec.initialCommand + "\n"
                        sendToSurface(surfaceID, promptLine)
                    }
                    await dagStore.updateStatus(id, status: .working)
                    var workingNode = spawningNode
                    workingNode.status = .working
                    return workingNode
                } else {
                    closeSurface(surfaceID)
                    surfaceByTask.removeValue(forKey: id)
                    let reason = "timed out waiting for agent readiness"
                    await dagStore.updateStatus(id, status: .failed, summary: reason)
                    var failedNode = spawningNode
                    failedNode.status = .failed
                    failedNode.summary = reason
                    return failedNode
                }
            } else {
                sendToSurface(surfaceID, spec.initialCommand)
                let node = SwarmTaskNode(
                    id: id, lane: .pty, agentKind: spec.agentKind, role: spec.role,
                    status: .spawning, surfaceID: surfaceID
                )
                await dagStore.recordSpawn(node)
                return node
            }
        }
    }

    /// Types `text` into a Lane B worker's surface, or starts a follow-up turn on a finished
    /// Lane A worker by resuming its CLI session.
    @discardableResult
    public func send(taskID: UUID, text: String) async -> Bool {
        if let surfaceID = surfaceByTask[taskID] {
            sendToSurface(surfaceID, text)
            await dagStore.updateStatus(taskID, status: .working)
            return true
        }
        guard let task = laneAByTask[taskID],
              let summary = await getHarnessRun(task.runID),
              summary.state != .running,
              let sessionIDStr = summary.agentSessionID,
              // ponytail: resume ids are UUIDs end to end (true for Claude/agy/Codex today); a CLI
              // with non-UUID session ids can't follow up until resumeSessionID becomes a String.
              let resumeUUID = UUID(uuidString: sessionIDStr),
              // Actor reentrancy: another `send` may have started a follow-up while this one
              // awaited `getHarnessRun` — only the first caller for a given run proceeds.
              laneAByTask[taskID]?.runID == task.runID
        else {
            return false
        }

        let newRunID = UUID()
        laneAByTask[taskID]?.runID = newRunID
        await dagStore.updateStatus(taskID, status: .working)
        _ = await startHarnessRun(newRunID, task.agentKind, text, task.cwd, task.profile, resumeUUID)
        guard laneAByTask[taskID]?.runID == newRunID else {
            // Terminated while the run was launching — don't leave an orphaned run behind.
            _ = await cancelHarnessRun(newRunID)
            return false
        }
        pollForCompletion(taskID: taskID, runID: newRunID)
        return true
    }

    /// Terminates a worker: Lane B closes its surface, Lane A cancels the harness run.
    /// Marks the DAG node `.cancelled` only when the underlying lane actually confirms the
    /// termination (Lane B's `closeSurface` is fire-and-forget so it's always treated as
    /// successful; Lane A's `cancelHarnessRun` can report `false` for an already-finished
    /// run, in which case the node's existing status is left alone rather than overwritten).
    @discardableResult
    public func terminate(taskID: UUID) async -> Bool {
        if let surfaceID = surfaceByTask[taskID] {
            closeSurface(surfaceID)
            surfaceByTask.removeValue(forKey: taskID)
            await dagStore.updateStatus(taskID, status: .cancelled)
            return true
        }
        // Removed before cancelling so a `send` suspended in `startHarnessRun` sees the task is
        // gone and cancels the run it just started (see the post-start check in `send`).
        guard let task = laneAByTask.removeValue(forKey: taskID) else { return false }
        let cancelled = await cancelHarnessRun(task.runID)
        if cancelled {
            await dagStore.updateStatus(taskID, status: .cancelled)
        }
        return cancelled
    }

    public func snapshot() async -> SwarmFleetSnapshot {
        await dagStore.snapshot()
    }

    /// Fire-and-forget: not `await`ed by `spawn()` (a 50-worker fleet spawning must return
    /// each `spawn()` call quickly, not block on every worker's eventual completion). Detached
    /// rather than structured under this actor because it must keep running after `spawn()`
    /// returns and long outlives any single method call — same shape as
    /// `RealPty`'s termination-handler `Task { await self?... }` hops elsewhere in this daemon,
    /// just started explicitly instead of from a C callback.
    private func pollForCompletion(taskID: UUID, runID: UUID) {
        let dagStore = dagStore
        let getHarnessRun = getHarnessRun
        let cancelHarnessRun = cancelHarnessRun
        let harnessRunTimeout = harnessRunTimeout
        Task.detached {
            var elapsed: Duration = .zero
            while true {
                try? await Task.sleep(for: .milliseconds(500))
                elapsed += .milliseconds(500)
                guard let summary = await getHarnessRun(runID) else {
                    await dagStore.updateStatus(taskID, status: .failed, summary: "harness run not found")
                    return
                }
                if summary.state == .running {
                    guard elapsed < harnessRunTimeout else {
                        _ = await cancelHarnessRun(runID)
                        await dagStore.updateStatus(
                            taskID, status: .failed,
                            summary: "timed out after \(Int(harnessRunTimeout.components.seconds))s with no response"
                        )
                        return
                    }
                    continue
                }
                let status: SwarmTaskStatus
                switch summary.state {
                case .succeeded: status = .succeeded
                case .failed: status = .failed
                case .cancelled: status = .cancelled
                case .running: status = .working // unreachable, guarded above
                }
                await dagStore.updateStatus(taskID, status: status, summary: summary.resultText)
                return
            }
        }
    }
}
