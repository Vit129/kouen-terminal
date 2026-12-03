import AppKit
import Foundation
import KouenCore
import KouenIPC
import OSLog

enum PaneResourceThresholds {
    static let pollInterval: TimeInterval = 5
    static let cpuWarningPercent: Double = 80
    static let cpuWarningSustainedPolls: Int = 2
    static let rssWarningBytes: UInt64 = 4 * 1024 * 1024 * 1024
}

struct ProcStatsSnapshot: Codable, Equatable, Sendable {
    struct TopProcess: Codable, Equatable, Sendable {
        let pid: Int32
        let command: String
        let cpuPercent: Double
        let rssBytes: UInt64
    }

    struct Root: Codable, Equatable, Sendable {
        let pid: Int32
        let alive: Bool
        let cpuPercent: Double
        let rssBytes: UInt64
        let processCount: Int
        let top: TopProcess?
    }

    let generatedAt: Date
    let roots: [Root]

    nonisolated static func decode(from data: Data) throws -> ProcStatsSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let withFractional = ISO8601DateFormatter()
            withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = withFractional.date(from: string) {
                return date
            }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = plain.date(from: string) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO8601 date: \(string)")
        }
        return try decoder.decode(ProcStatsSnapshot.self, from: data)
    }
}

struct PaneResourceStats: Equatable, Sendable {
    let surfaceID: SurfaceID
    let paneLabel: String
    let pid: Int32
    let cpuPercent: Double
    let rssBytes: UInt64
    let processCount: Int
    let top: ProcStatsSnapshot.TopProcess?
}

struct SessionResourceSummary: Equatable, Sendable {
    let sessionID: SessionID
    let cpuPercent: Double
    let rssBytes: UInt64
    let panes: [PaneResourceStats]
    let isWarning: Bool

    var labelText: String {
        "\(Self.formatCPU(cpuPercent)) · \(Self.formatMemory(rssBytes))"
    }

    var tooltipText: String {
        panes.map { pane in
            let base = "\(pane.paneLabel): \(Self.formatCPU(pane.cpuPercent)) · \(Self.formatMemory(pane.rssBytes))"
            guard let top = pane.top else { return base }
            let cmd = top.command.isEmpty ? "pid \(top.pid)" : top.command
            return "\(base) · top: \(cmd) (\(Self.formatCPU(top.cpuPercent)), \(Self.formatMemory(top.rssBytes)))"
        }.joined(separator: "\n")
    }

    static func formatCPU(_ cpuPercent: Double) -> String {
        let clamped = max(0, cpuPercent)
        return "\(Int(clamped.rounded()))%"
    }

    static func formatMemory(_ bytes: UInt64) -> String {
        let kb: UInt64 = 1024
        let mb: UInt64 = kb * 1024
        let gb: UInt64 = mb * 1024
        if bytes < kb { return "\(bytes) B" }
        if bytes < mb { return "\(Int((Double(bytes) / Double(kb)).rounded())) KB" }
        if bytes < gb { return "\(Int((Double(bytes) / Double(mb)).rounded())) MB" }
        return String(format: "%.1f GB", Double(bytes) / Double(gb))
    }

    static func nextCPUStreak(previous: Int, cpuPercent: Double) -> Int {
        cpuPercent > PaneResourceThresholds.cpuWarningPercent ? previous + 1 : 0
    }

    static func isWarningTriggered(cpuStreak: Int, rssBytes: UInt64) -> Bool {
        cpuStreak >= PaneResourceThresholds.cpuWarningSustainedPolls
            || rssBytes > PaneResourceThresholds.rssWarningBytes
    }

    static func summarize(
        sessionID: SessionID,
        panes: [PaneResourceStats],
        cpuStreak: Int
    ) -> SessionResourceSummary? {
        guard !panes.isEmpty else { return nil }
        let totalCPU = panes.reduce(0.0) { $0 + $1.cpuPercent }
        let totalRSS = panes.reduce(UInt64(0)) { $0 &+ $1.rssBytes }
        let warning = isWarningTriggered(cpuStreak: cpuStreak, rssBytes: totalRSS)
        return SessionResourceSummary(
            sessionID: sessionID,
            cpuPercent: totalCPU,
            rssBytes: totalRSS,
            panes: panes,
            isWarning: warning
        )
    }
}

struct PaneResourceTarget: Equatable, Sendable {
    let sessionID: SessionID
    let surfaceID: SurfaceID
    let paneLabel: String
    let pid: Int32
}

@Observable @MainActor
final class PaneResourcePoller {
    typealias Runner = @Sendable (_ executable: String, _ arguments: [String]) async -> ProcessResult

    static let shared = PaneResourcePoller()
    private static let logger = Logger(subsystem: "com.vit129.kouen", category: "resources")

    private(set) var statsBySurface: [SurfaceID: PaneResourceStats] = [:]
    private(set) var summariesBySession: [SessionID: SessionResourceSummary] = [:]

    private let pollInterval: TimeInterval
    private let snapshotProvider: @MainActor () -> SessionSnapshot
    private let settingsPathProvider: @MainActor () -> String?
    private let cliResolver: @Sendable (String?) -> String?
    private let shouldPoll: @MainActor () -> Bool
    private let runner: Runner
    private let logMessage: @MainActor (String) -> Void

    private var isRefreshing = false
    private var didLogMissingCLI = false
    private var didLogPollError = false
    private var cpuStreakBySession: [SessionID: Int] = [:]
    private var pollTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    init(
        pollInterval: TimeInterval = PaneResourceThresholds.pollInterval,
        snapshotProvider: @MainActor @escaping () -> SessionSnapshot = { SessionCoordinator.shared.snapshot },
        settingsPathProvider: @MainActor @escaping () -> String? = { SessionCoordinator.shared.settings.agentBridgePath },
        cliResolver: @Sendable @escaping (String?) -> String? = { AgentBridgeCLI.resolve(settingsPath: $0) },
        shouldPoll: @MainActor @escaping () -> Bool = {
            guard !AppIdleThrottle.shared.isSuspended else { return false }
            guard NSApp.isActive, !NSApp.isHidden else { return false }
            return NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized }
        },
        runner: @escaping Runner = { executable, arguments in
            await ProcessRunner.runAsync(executable: executable, arguments: arguments, timeout: 4)
        },
        logMessage: @MainActor @escaping (String) -> Void = { message in
            logger.info("\(message, privacy: .public)")
        }
    ) {
        self.pollInterval = pollInterval
        self.snapshotProvider = snapshotProvider
        self.settingsPathProvider = settingsPathProvider
        self.cliResolver = cliResolver
        self.shouldPoll = shouldPoll
        self.runner = runner
        self.logMessage = logMessage
    }

    isolated deinit {
        pollTask?.cancel()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func summary(for sessionID: SessionID) -> SessionResourceSummary? {
        summariesBySession[sessionID]
    }

    func start() {
        guard pollTask == nil else { return }
        let interval = pollInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.shouldPoll() {
                    await self.refresh()
                }
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
            }
        }

        let wakeNames: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didUnhideNotification,
            AppIdleThrottle.didResume,
        ]
        for name in wakeNames {
            let observer = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.shouldPoll() else { return }
                    await self.refresh()
                }
            }
            observers.append(observer)
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let targets = Self.collectTargets(from: snapshotProvider())
        guard !targets.isEmpty else {
            statsBySurface = [:]
            summariesBySession = [:]
            cpuStreakBySession = [:]
            return
        }

        var uniquePIDs: [Int32] = []
        var seenPIDs = Set<Int32>()
        for target in targets where seenPIDs.insert(target.pid).inserted {
            uniquePIDs.append(target.pid)
        }
        // paneAgents is a dictionary, so collection order is not stable between polls.
        uniquePIDs.sort()

        let arguments = ["proc-stats", "--json"] + uniquePIDs.flatMap { ["--pid", String($0)] }
        let settingsPath = settingsPathProvider()
        let resolve = cliResolver
        let run = runner

        enum PollOutcome: Sendable {
            case missingCLI
            case success(ProcStatsSnapshot)
            case failure(String)
        }

        let outcome: PollOutcome = await Task.detached(priority: .utility) {
            guard let cliPath = resolve(settingsPath) else {
                return .missingCLI
            }
            let result = await run(cliPath, arguments)
            guard !result.isTimedOut, result.exitCode == 0 else {
                let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(detail.isEmpty ? "agent-bridge proc-stats exited \(result.exitCode)" : detail)
            }
            do {
                let decoded = try ProcStatsSnapshot.decode(from: Data(result.stdout.utf8))
                return .success(decoded)
            } catch {
                return .failure("Failed to decode agent-bridge proc-stats JSON: \(error.localizedDescription)")
            }
        }.value

        switch outcome {
        case .missingCLI:
            statsBySurface = [:]
            summariesBySession = [:]
            cpuStreakBySession = [:]
            if !didLogMissingCLI {
                didLogMissingCLI = true
                logMessage("agent-bridge CLI not found; pane resource usage disabled.")
            }
        case let .success(decoded):
            didLogMissingCLI = false
            didLogPollError = false
            applyDecodedSnapshot(decoded, targets: targets)
        case let .failure(message):
            didLogMissingCLI = false
            if !didLogPollError {
                didLogPollError = true
                logMessage(message)
            }
        }
    }

    private func applyDecodedSnapshot(_ decoded: ProcStatsSnapshot, targets: [PaneResourceTarget]) {
        let rootsByPID = Dictionary(decoded.roots.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })

        var nextStats: [SurfaceID: PaneResourceStats] = [:]
        var panesBySession: [SessionID: [PaneResourceStats]] = [:]

        for target in targets {
            guard let root = rootsByPID[target.pid], root.alive else { continue }
            let stats = PaneResourceStats(
                surfaceID: target.surfaceID,
                paneLabel: target.paneLabel,
                pid: target.pid,
                cpuPercent: root.cpuPercent,
                rssBytes: root.rssBytes,
                processCount: root.processCount,
                top: root.top
            )
            nextStats[target.surfaceID] = stats
            panesBySession[target.sessionID, default: []].append(stats)
        }

        var nextStreaks: [SessionID: Int] = [:]
        var nextSummaries: [SessionID: SessionResourceSummary] = [:]
        for (sessionID, panes) in panesBySession {
            let totalCPU = panes.reduce(0.0) { $0 + $1.cpuPercent }
            let streak = SessionResourceSummary.nextCPUStreak(
                previous: cpuStreakBySession[sessionID] ?? 0,
                cpuPercent: totalCPU
            )
            nextStreaks[sessionID] = streak
            if let summary = SessionResourceSummary.summarize(
                sessionID: sessionID,
                panes: panes,
                cpuStreak: streak
            ) {
                nextSummaries[sessionID] = summary
            }
        }

        cpuStreakBySession = nextStreaks
        statsBySurface = nextStats
        summariesBySession = nextSummaries
    }

    static func collectTargets(from snapshot: SessionSnapshot) -> [PaneResourceTarget] {
        var targets: [PaneResourceTarget] = []
        var seenSurfaces = Set<SurfaceID>()

        for workspace in snapshot.workspaces {
            for session in workspace.sessions {
                for tab in session.tabs {
                    let surfaces = tab.rootPane.allLeaves().flatMap(\.surfaces)
                    let surfacesByID = Dictionary(
                        surfaces.map { ($0.id, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    let primarySurfaceID = tab.rootPane.surfaceID

                    for surface in surfaces {
                        let surfaceID = surface.id
                        let key = surfaceID.uuidString
                        let detectedAgent = tab.paneAgents?[key] ?? (surfaceID == primarySurfaceID ? tab.agent : nil)

                        let resolvedPID: Int32? = {
                            if let surfacePID = surface.pid, surfacePID > 0 {
                                return surfacePID
                            }
                            if let agentPID = detectedAgent?.pid, agentPID > 0 {
                                return agentPID
                            }
                            return nil
                        }()

                        guard let pid = resolvedPID, pid > 0 else { continue }
                        guard seenSurfaces.insert(surfaceID).inserted else { continue }

                        let label: String = {
                            if let explicitLabel = surface.label?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !explicitLabel.isEmpty {
                                return explicitLabel
                            }
                            if let agentName = detectedAgent?.kind.displayName, !agentName.isEmpty {
                                return agentName
                            }
                            let title = surface.title.trimmingCharacters(in: .whitespacesAndNewlines)
                            return title.isEmpty ? "Shell" : title
                        }()

                        targets.append(PaneResourceTarget(
                            sessionID: session.id,
                            surfaceID: surfaceID,
                            paneLabel: label,
                            pid: pid
                        ))
                    }

                    if let paneAgents = tab.paneAgents, !paneAgents.isEmpty {
                        for (surfaceKey, agent) in paneAgents.sorted(by: { $0.key < $1.key }) {
                            guard agent.pid > 0, let surfaceID = UUID(uuidString: surfaceKey) else { continue }
                            guard seenSurfaces.insert(surfaceID).inserted else { continue }
                            let surface = surfacesByID[surfaceID]
                            let label = surface?.label ?? surface?.title ?? agent.kind.displayName
                            targets.append(PaneResourceTarget(
                                sessionID: session.id,
                                surfaceID: surfaceID,
                                paneLabel: label,
                                pid: agent.pid
                            ))
                        }
                    }
                }
            }
        }

        return targets
    }
}
