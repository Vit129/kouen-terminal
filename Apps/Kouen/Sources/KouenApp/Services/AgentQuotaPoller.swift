import AppKit
import Foundation
import KouenCore
import OSLog

struct AgentQuotaSnapshot: Codable, Equatable, Sendable {
    enum Status: String, Codable, Equatable, Sendable {
        case ok
        case low
        case critical
        case stale
        case unknown
    }

    struct Window: Codable, Equatable, Sendable {
        let label: String
        let usedPercent: Double?
        let remainingPercent: Double?
        let resetsAt: Date?

        var formattedRemaining: String {
            guard let remainingPercent else { return "—" }
            let clamped = max(0, min(100, remainingPercent))
            return "\(Int(clamped.rounded(.towardZero)))%"
        }
    }

    struct Provider: Codable, Equatable, Sendable, Identifiable {
        let id: String
        let name: String
        let enabled: Bool
        let windows: [Window]
        let status: Status
        let updatedAt: Date?

        var shortName: String {
            switch id {
            case "claude": return "Claude"
            case "agy": return "Agy"
            case "copilot": return "Copilot"
            case "codex": return "Codex"
            default: return name
            }
        }

        var tightestWindow: Window? {
            windows
                .filter { $0.remainingPercent != nil }
                .min { ($0.remainingPercent ?? .infinity) < ($1.remainingPercent ?? .infinity) }
        }

        /// Agent whose icon stands in for `shortName` in the pill; nil falls back to the name.
        var agentKind: AgentKind? {
            switch id {
            case "claude": return .claudeCode
            case "agy": return .antigravity
            case "copilot": return .copilot
            case "codex": return .codex
            default: return nil
            }
        }

        var percentText: String { tightestWindow?.formattedRemaining ?? "—" }

        var pillText: String {
            let pct = tightestWindow?.formattedRemaining ?? "—"
            return "\(shortName) \(pct)"
        }

        func tooltipText(now: Date = Date(), timeZone: TimeZone = .current) -> String {
            var lines: [String] = [name]
            for window in windows {
                var detail = "\(window.label): \(window.formattedRemaining) left"
                if let resetsAt = window.resetsAt {
                    detail += " · resets \(Self.formatResetDate(resetsAt, now: now, timeZone: timeZone))"
                }
                lines.append(detail)
            }
            if let updatedAt {
                let minutes = max(0, Int(now.timeIntervalSince(updatedAt) / 60))
                lines.append("updated \(minutes) min ago")
            } else {
                lines.append("updated unknown")
            }
            return lines.joined(separator: "\n")
        }

        private static func formatResetDate(_ date: Date, now: Date, timeZone: TimeZone) -> String {
            let formatter = DateFormatter()
            formatter.timeZone = timeZone
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            if calendar.isDate(date, inSameDayAs: now) {
                formatter.dateStyle = .none
                formatter.timeStyle = .short
            } else {
                formatter.dateFormat = "MMM d, HH:mm"
            }
            return formatter.string(from: date)
        }
    }

    struct RouteDecision: Codable, Equatable, Sendable {
        let requested: String?
        let target: String?
        let reason: String?
        let routeStatus: String?
    }

    struct Routing: Codable, Equatable, Sendable {
        let claudeToAgy: RouteDecision?
        let agyToClaude: RouteDecision?
    }

    let generatedAt: Date
    let providers: [Provider]
    let routing: Routing?

    nonisolated static func decode(from data: Data) throws -> AgentQuotaSnapshot {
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
        return try decoder.decode(AgentQuotaSnapshot.self, from: data)
    }
}

@Observable @MainActor
final class AgentQuotaPoller {
    typealias Runner = @Sendable (_ executable: String, _ arguments: [String]) async -> ProcessResult

    static let shared = AgentQuotaPoller()
    static let dashboardURL = URL(string: "http://127.0.0.1:43127")!

    private static let logger = Logger(subsystem: "com.vit129.kouen", category: "quota")

    private(set) var snapshot: AgentQuotaSnapshot?

    var enabledProviders: [AgentQuotaSnapshot.Provider] {
        snapshot?.providers.filter(\.enabled) ?? []
    }

    private let pollInterval: TimeInterval
    private let settingsPathProvider: @MainActor () -> String?
    private let cliResolver: @Sendable (String?) -> String?
    private let runner: Runner
    private let logMessage: @MainActor (String) -> Void

    private var isRefreshing = false
    private var didLogMissingCLI = false
    private var didLogPollError = false
    private var pollTask: Task<Void, Never>?
    private var activateObserver: NSObjectProtocol?

    init(
        pollInterval: TimeInterval = 60,
        settingsPathProvider: @MainActor @escaping () -> String? = { SessionCoordinator.shared.settings.agentBridgePath },
        cliResolver: @Sendable @escaping (String?) -> String? = { AgentBridgeCLI.resolve(settingsPath: $0) },
        runner: @escaping Runner = { executable, arguments in
            await ProcessRunner.runAsync(executable: executable, arguments: arguments, timeout: 10)
        },
        logMessage: @MainActor @escaping (String) -> Void = { message in
            logger.info("\(message, privacy: .public)")
        }
    ) {
        self.pollInterval = pollInterval
        self.settingsPathProvider = settingsPathProvider
        self.cliResolver = cliResolver
        self.runner = runner
        self.logMessage = logMessage
    }

    isolated deinit {
        pollTask?.cancel()
        if let activateObserver {
            NotificationCenter.default.removeObserver(activateObserver)
        }
    }

    func start() {
        guard pollTask == nil else { return }
        let interval = pollInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
            }
        }
        activateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refresh()
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        if let activateObserver {
            NotificationCenter.default.removeObserver(activateObserver)
            self.activateObserver = nil
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let settingsPath = settingsPathProvider()
        let resolve = cliResolver
        let run = runner

        enum PollOutcome: Sendable {
            case missingCLI
            case success(AgentQuotaSnapshot)
            case failure(String)
        }

        let outcome: PollOutcome = await Task.detached(priority: .utility) {
            guard let cliPath = resolve(settingsPath) else {
                return .missingCLI
            }
            let result = await run(cliPath, ["quota", "--json"])
            guard !result.isTimedOut, result.exitCode == 0 else {
                let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(detail.isEmpty ? "agent-bridge quota exited \(result.exitCode)" : detail)
            }
            do {
                let decoded = try AgentQuotaSnapshot.decode(from: Data(result.stdout.utf8))
                return .success(decoded)
            } catch {
                return .failure("Failed to decode agent-bridge quota JSON: \(error.localizedDescription)")
            }
        }.value

        switch outcome {
        case .missingCLI:
            snapshot = nil
            if !didLogMissingCLI {
                didLogMissingCLI = true
                logMessage("agent-bridge CLI not found; quota indicator disabled.")
            }
        case let .success(decoded):
            didLogMissingCLI = false
            didLogPollError = false
            snapshot = decoded
        case let .failure(message):
            didLogMissingCLI = false
            if !didLogPollError {
                didLogPollError = true
                logMessage(message)
            }
        }
    }
}
