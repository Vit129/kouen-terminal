import Foundation
import KouenIPC

/// A scheduled agent launch, addressable via `kouen-mcp`. Fires by spawning a session
/// in `repoPath`, launching `agent`, then typing `prompt` into it — same mechanism a
/// human or `kouenSpawnAgent` uses. `intervalMinutes == 0` disables auto-fire (manual
/// / run-now only). Connection to `agent-memory/plans` is deliberately not modeled
/// here — the `prompt` field is free text, and a prompt like "ทำต่อ p40" relies on the
/// launched agent's own CLAUDE.md continuation convention, not on Kouen understanding
/// plan files.
public struct KouenAutomation: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var repoPath: String
    public var workspaceID: UUID?
    public var agent: String
    public var prompt: String
    public var intervalMinutes: Int
    public var enabled: Bool
    public var lastRunAt: Date?
    public var lastRunStatus: String?
    public var nextRunAt: Date?
    public let createdAt: Date
    public var updatedAt: Date
    public var schedule: AutomationSchedule?
    public var precheckCommand: String?
    public var precheckTimeoutSeconds: Int?
    public var model: String?
    public var effort: String?
    public var workspaceMode: String?
    public var baseBranch: String?
    public var graceSeconds: Int?
    public var sessionMode: String?
    public var lastSessionID: String?

    public var effectiveSchedule: AutomationSchedule {
        schedule ?? (intervalMinutes > 0 ? .interval(intervalMinutes) : .manual)
    }

    public var autoFires: Bool {
        effectiveSchedule.kind != .manual
    }

    public var effectiveWorkspaceMode: String {
        workspaceMode == "worktree" ? "worktree" : "current"
    }

    public var effectiveSessionMode: String {
        sessionMode == "reuse" ? "reuse" : "fresh"
    }

    public var effectiveGraceSeconds: Int {
        graceSeconds ?? 0
    }

    public init(
        id: UUID = UUID(), repoPath: String, workspaceID: UUID? = nil, agent: String,
        prompt: String, intervalMinutes: Int, enabled: Bool = true,
        lastRunAt: Date? = nil, lastRunStatus: String? = nil, nextRunAt: Date? = nil,
        createdAt: Date = Date(), updatedAt: Date = Date(),
        schedule: AutomationSchedule? = nil,
        precheckCommand: String? = nil,
        precheckTimeoutSeconds: Int? = nil,
        model: String? = nil,
        effort: String? = nil,
        workspaceMode: String? = nil,
        baseBranch: String? = nil,
        graceSeconds: Int? = nil,
        sessionMode: String? = nil,
        lastSessionID: String? = nil
    ) {
        self.id = id
        self.repoPath = repoPath
        self.workspaceID = workspaceID
        self.agent = agent
        self.prompt = prompt
        self.intervalMinutes = intervalMinutes
        self.enabled = enabled
        self.lastRunAt = lastRunAt
        self.lastRunStatus = lastRunStatus
        self.nextRunAt = nextRunAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.schedule = schedule
        self.precheckCommand = precheckCommand
        self.precheckTimeoutSeconds = precheckTimeoutSeconds
        self.model = model
        self.effort = effort
        self.workspaceMode = workspaceMode
        self.baseBranch = baseBranch
        self.graceSeconds = graceSeconds
        self.sessionMode = sessionMode
        self.lastSessionID = lastSessionID
    }
}

/// Daemon-owned Automation storage, mirroring `TaskStore`'s persistence shape.
public final class AutomationStore: @unchecked Sendable {
    private var automations: [KouenAutomation] = []
    private let lock = NSLock()
    private let url: URL

    public init(url: URL = KouenPaths.automationsURL) {
        self.url = url
        self.automations = Self.loadFromDisk(at: url)
    }

    public func list() -> [KouenAutomation] {
        lock.lock(); defer { lock.unlock() }
        return automations
    }

    public func get(id: UUID) -> KouenAutomation? {
        lock.lock(); defer { lock.unlock() }
        return automations.first { $0.id == id }
    }

    /// Skips enabled auto-firing jobs whose scheduled slot is older than their grace window.
    /// Records "missed: <time>" and advances nextRunAt; never touches lastRunAt.
    @discardableResult
    public func skipMissed(asOf now: Date, timeZone: TimeZone = .current) -> [KouenAutomation] {
        lock.lock()
        var skipped: [KouenAutomation] = []
        for index in automations.indices {
            let item = automations[index]
            guard item.enabled,
                  item.autoFires,
                  let scheduled = item.nextRunAt,
                  AutomationGrace.isMissed(nextRunAt: scheduled, graceSeconds: item.graceSeconds, now: now)
            else { continue }
            automations[index].lastRunStatus = AutomationGrace.missedStatus(scheduled: scheduled, timeZone: timeZone)
            automations[index].updatedAt = now
            automations[index].nextRunAt = Self.nextRunAt(for: item.effectiveSchedule, from: now, firstFire: false)
            skipped.append(automations[index])
        }
        let toSave = skipped.isEmpty ? nil : automations
        lock.unlock()
        if let toSave {
            save(toSave)
        }
        return skipped
    }

    /// Enabled automations whose `nextRunAt` has passed. Manual automations
    /// never appear here (manual/run-now only).
    public func dueAutomations(asOf now: Date) -> [KouenAutomation] {
        lock.lock(); defer { lock.unlock() }
        return automations.filter {
            $0.enabled && $0.autoFires && ($0.nextRunAt.map { $0 <= now } ?? false)
        }
    }

    @discardableResult
    public func create(
        repoPath: String, workspaceID: UUID?, agent: String, prompt: String, intervalMinutes: Int,
        schedule: AutomationSchedule? = nil, options: AutomationOptions = AutomationOptions()
    ) -> KouenAutomation {
        lock.lock()
        let now = Date()
        let effective = schedule ?? (intervalMinutes > 0 ? .interval(intervalMinutes) : .manual)
        let storedInterval = effective.kind == .interval ? (effective.intervalMinutes ?? 0) : 0
        var automation = KouenAutomation(
            repoPath: repoPath, workspaceID: workspaceID, agent: agent, prompt: prompt,
            intervalMinutes: storedInterval,
            schedule: schedule,
            precheckCommand: Self.nonEmpty(options.precheckCommand),
            precheckTimeoutSeconds: options.precheckTimeoutSeconds,
            model: Self.nonEmpty(options.model),
            effort: Self.nonEmpty(options.effort),
            workspaceMode: Self.nonEmpty(options.workspaceMode),
            baseBranch: Self.nonEmpty(options.baseBranch),
            graceSeconds: options.graceSeconds ?? AutomationGrace.defaultSeconds,
            sessionMode: Self.nonEmpty(options.sessionMode)
        )
        automation.nextRunAt = Self.nextRunAt(for: effective, from: now, firstFire: true)
        automations.append(automation)
        let toSave = automations
        lock.unlock()
        save(toSave)
        return automation
    }

    @discardableResult
    public func update(
        id: UUID, repoPath: String?, agent: String?, prompt: String?, intervalMinutes: Int?,
        schedule: AutomationSchedule? = nil, options: AutomationOptions? = nil
    ) -> KouenAutomation? {
        lock.lock()
        guard let index = automations.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return nil
        }
        let now = Date()
        if let repoPath {
            if repoPath != automations[index].repoPath {
                automations[index].lastSessionID = nil
            }
            automations[index].repoPath = repoPath
        }
        if let agent {
            if agent != automations[index].agent {
                automations[index].lastSessionID = nil
            }
            automations[index].agent = agent
        }
        if let prompt { automations[index].prompt = prompt }
        if let schedule {
            automations[index].schedule = schedule
            automations[index].intervalMinutes = schedule.kind == .interval ? (schedule.intervalMinutes ?? 0) : 0
            automations[index].nextRunAt = Self.nextRunAt(for: schedule, from: now, firstFire: true)
        } else if let intervalMinutes {
            automations[index].schedule = nil
            automations[index].intervalMinutes = intervalMinutes
            let effective = intervalMinutes > 0 ? AutomationSchedule.interval(intervalMinutes) : .manual
            automations[index].nextRunAt = Self.nextRunAt(for: effective, from: now, firstFire: true)
        }
        if let options {
            if let precheck = options.precheckCommand {
                automations[index].precheckCommand = Self.nonEmpty(precheck)
            }
            if let timeout = options.precheckTimeoutSeconds {
                automations[index].precheckTimeoutSeconds = timeout
            }
            if let model = options.model {
                automations[index].model = Self.nonEmpty(model)
            }
            if let effort = options.effort {
                automations[index].effort = Self.nonEmpty(effort)
            }
            if let workspaceMode = options.workspaceMode {
                automations[index].workspaceMode = Self.nonEmpty(workspaceMode)
            }
            if let baseBranch = options.baseBranch {
                automations[index].baseBranch = Self.nonEmpty(baseBranch)
            }
            if let g = options.graceSeconds {
                automations[index].graceSeconds = g
            }
            if let sessionMode = options.sessionMode {
                automations[index].sessionMode = Self.nonEmpty(sessionMode)
            }
        }
        automations[index].updatedAt = now
        let updated = automations[index]
        let toSave = automations
        lock.unlock()
        save(toSave)
        return updated
    }

    @discardableResult
    public func setEnabled(id: UUID, enabled: Bool) -> KouenAutomation? {
        lock.lock()
        guard let index = automations.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return nil
        }
        let now = Date()
        automations[index].enabled = enabled
        if enabled, automations[index].autoFires {
            automations[index].nextRunAt = Self.nextRunAt(
                for: automations[index].effectiveSchedule, from: now, firstFire: true
            )
        }
        automations[index].updatedAt = now
        let updated = automations[index]
        let toSave = automations
        lock.unlock()
        save(toSave)
        return updated
    }

    @discardableResult
    public func delete(id: UUID) -> Bool {
        lock.lock()
        guard let index = automations.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return false
        }
        automations.remove(at: index)
        let toSave = automations
        lock.unlock()
        save(toSave)
        return true
    }

    /// Records a fire attempt and reschedules `nextRunAt` (or clears it for
    /// run-once/manual automations).
    @discardableResult
    public func recordRun(id: UUID, status: String, at now: Date = Date()) -> KouenAutomation? {
        lock.lock()
        guard let index = automations.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return nil
        }
        automations[index].lastRunAt = now
        automations[index].lastRunStatus = status
        automations[index].updatedAt = now
        automations[index].nextRunAt = Self.nextRunAt(
            for: automations[index].effectiveSchedule, from: now, firstFire: false
        )
        let updated = automations[index]
        let toSave = automations
        lock.unlock()
        save(toSave)
        return updated
    }

    /// Records the daemon-owned `lastSessionID` for an automation without touching run timestamps or schedule.
    @discardableResult
    public func recordSessionID(id: UUID, sessionID: String?) -> KouenAutomation? {
        lock.lock()
        guard let index = automations.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return nil
        }
        automations[index].lastSessionID = sessionID
        automations[index].updatedAt = Date()
        let updated = automations[index]
        let toSave = automations
        lock.unlock()
        save(toSave)
        return updated
    }

    /// Advances `nextRunAt` without touching `lastRunAt` or `lastRunStatus`.
    /// Used before dispatching an off-lock precheck so the next tick won't re-pick the job.
    @discardableResult
    public func advanceSchedule(id: UUID, from now: Date = Date()) -> KouenAutomation? {
        lock.lock()
        guard let index = automations.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return nil
        }
        automations[index].updatedAt = now
        automations[index].nextRunAt = Self.nextRunAt(
            for: automations[index].effectiveSchedule, from: now, firstFire: false
        )
        let updated = automations[index]
        let toSave = automations
        lock.unlock()
        save(toSave)
        return updated
    }

    private static func nextRunAt(for schedule: AutomationSchedule, from now: Date, firstFire: Bool) -> Date? {
        switch schedule.kind {
        case .manual:
            return nil
        case .interval:
            guard let m = schedule.intervalMinutes, m > 0 else { return nil }
            return firstFire ? now : now.addingTimeInterval(TimeInterval(m * 60))
        case .hourly, .daily, .weekdays, .weekly, .cron:
            return schedule.nextRun(after: now)
        }
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    private static func loadFromDisk(at url: URL) -> [KouenAutomation] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let automations = try? decoder.decode([KouenAutomation].self, from: data) else {
            KouenPaths.backupCorruptFile(at: url, label: "KouenDaemon")
            return []
        }
        return automations
    }

    private func save(_ snapshot: [KouenAutomation]) {
        try? KouenPaths.ensureDirectories()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
