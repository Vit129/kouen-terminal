import Foundation

/// Declares whether an agent supports headless execution through `ClaudeCodeHarness`
/// and what security/session guarantees its CLI adapter provides.
public enum AgentHeadlessCapability: Sendable, Equatable {
    /// Interactive PTY only (no `HeadlessCLIAdapter` registered).
    case none
    /// Supported by a `HeadlessCLIAdapter` in `KouenDaemonCore`.
    case structuredAdapter(
        enforcesReadonlyProfile: Bool,
        supportsCallerSessionID: Bool,
        supportsSessionResume: Bool
    )

    public var hasStructuredAdapter: Bool {
        if case .structuredAdapter = self { return true }
        return false
    }
}

/// Pure, immutable, `Sendable` provider descriptor for one `AgentKind`.
/// Single source of truth for identity, process detection, CLI launch/resume,
/// aliases, config/history paths, and headless capabilities.
public struct AgentProviderDescriptor: Sendable, Equatable {
    public let kind: AgentKind
    public let displayName: String
    /// Short label for compact UI chips (e.g. History filter pills: "Claude", "Copilot").
    public let shortName: String
    /// Label for Automation picker rows (e.g. "Antigravity (agy)", "Generic").
    public let automationLabel: String
    /// Two-letter sidebar chip (uppercase).
    public let chip: String
    /// Six-digit hex status-dot color without `#`.
    public let dotHex: String
    /// Canonical UI sort order across pickers and forms.
    public let sortOrder: Int

    /// Primary executable name (matches `launchConfig.binary`).
    public let binary: String
    /// Lowercased executable basenames matched by `AgentDetector` (`AgentTable.default`).
    /// Empty for `.generic`.
    public let executables: [String]
    /// Accepted CLI/MCP/routing aliases (lowercased), in addition to `kind.rawValue` and `binary`.
    public let aliases: [String]
    /// Interactive CLI launch & resume configuration.
    public let launchConfig: AgentLaunchConfig
    /// False for GUI-only launchers like `.cursor` that cannot receive conversational stdin prompts.
    public let supportsInteractivePrompt: Bool

    /// Home-relative native auth/config paths checked by `AgentAvailabilityChecker`.
    /// Empty means "no known file convention — do not flag false needs-key".
    public let nativeAuthPaths: [String]
    /// Home-relative MCP server config file path, or `nil` if unsupported by `MCPConfigWriter`.
    public let mcpConfigRelativePath: String?
    /// Home-relative transcript store directories watched by `AgentHistoryScanner`.
    public let historyStoreRelativePaths: [String]
    /// Skill prefix used by `AgentHandoffBuilder.handoffSkillPrompt(for:)` (e.g. `"/handoff"`, `"$handoff"`).
    public let handoffSkillPrefix: String?

    /// Default permission profile for headless swarm workers of this kind.
    public let defaultWorkerProfile: AgentExecutionProfile
    /// Headless harness capability metadata (verified against `ClaudeCodeHarness.defaultAdapters` in tests).
    public let headlessCapability: AgentHeadlessCapability

    public init(
        kind: AgentKind,
        displayName: String,
        shortName: String,
        automationLabel: String,
        chip: String,
        dotHex: String,
        sortOrder: Int,
        binary: String,
        executables: [String],
        aliases: [String],
        launchConfig: AgentLaunchConfig,
        supportsInteractivePrompt: Bool,
        nativeAuthPaths: [String],
        mcpConfigRelativePath: String?,
        historyStoreRelativePaths: [String],
        handoffSkillPrefix: String?,
        defaultWorkerProfile: AgentExecutionProfile,
        headlessCapability: AgentHeadlessCapability
    ) {
        self.kind = kind
        self.displayName = displayName
        self.shortName = shortName
        self.automationLabel = automationLabel
        self.chip = chip
        self.dotHex = dotHex
        self.sortOrder = sortOrder
        self.binary = binary
        self.executables = executables
        self.aliases = aliases
        self.launchConfig = launchConfig
        self.supportsInteractivePrompt = supportsInteractivePrompt
        self.nativeAuthPaths = nativeAuthPaths
        self.mcpConfigRelativePath = mcpConfigRelativePath
        self.historyStoreRelativePaths = historyStoreRelativePaths
        self.handoffSkillPrefix = handoffSkillPrefix
        self.defaultWorkerProfile = defaultWorkerProfile
        self.headlessCapability = headlessCapability
    }
}

/// Exhaustive compile-time registry of every `AgentKind`.
public enum AgentProviderRegistry: Sendable {
    /// Exhaustive `switch kind` (NO `default:`): adding a new `AgentKind` case forces
    /// declaring every descriptor field at compile time.
    public static func descriptor(for kind: AgentKind) -> AgentProviderDescriptor {
        switch kind {
        case .codex:
            return AgentProviderDescriptor(
                kind: .codex,
                displayName: "Codex",
                shortName: "Codex",
                automationLabel: "Codex",
                chip: "CX",
                dotHex: "10a37f",
                sortOrder: 1,
                binary: "codex",
                executables: ["codex", "codex-cli"],
                aliases: ["codex", "cx"],
                launchConfig: AgentLaunchConfig(
                    binary: "codex",
                    supportedModes: [.local, .remoteControl],
                    cloudFallback: .remoteControl,
                    launchFlags: [:],
                    resumeStyle: .subcommand("resume"),
                    appendModeFlagsOnResume: false,
                    modelFlag: "-m",
                    effortFlag: "-c",
                    effortValuePrefix: "model_reasoning_effort="
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [".codex/auth.json"],
                mcpConfigRelativePath: ".codex/config.toml",
                historyStoreRelativePaths: [".codex"],
                handoffSkillPrefix: "$handoff",
                defaultWorkerProfile: .edit,
                headlessCapability: .structuredAdapter(
                    enforcesReadonlyProfile: true,
                    supportsCallerSessionID: false,
                    supportsSessionResume: true
                )
            )

        case .claudeCode:
            return AgentProviderDescriptor(
                kind: .claudeCode,
                displayName: "Claude Code",
                shortName: "Claude",
                automationLabel: "Claude Code",
                chip: "CC",
                dotHex: "c47b58",
                sortOrder: 0,
                binary: "claude",
                executables: ["claude", "claude-code", "claude-cli"],
                aliases: ["claude", "claude-code", "claudecode", "cc"],
                launchConfig: AgentLaunchConfig(
                    binary: "claude",
                    supportedModes: [.local, .remoteControl, .cloud],
                    cloudFallback: .remoteControl,
                    launchFlags: [
                        .cloud: ["--cloud"],
                        .remoteControl: [
                            "--remote-control",
                            "--remote-control-session-name-prefix",
                            AgentLaunchCommands.remoteControlNamePrefix,
                        ],
                    ],
                    resumeStyle: .flag("--resume"),
                    appendModeFlagsOnResume: true,
                    modelFlag: "--model",
                    effortFlag: "--effort",
                    sessionIDFlag: "--session-id"
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [".claude/.credentials.json", ".claude.json"],
                mcpConfigRelativePath: ".claude.json",
                historyStoreRelativePaths: [".claude/projects"],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .structuredAdapter(
                    enforcesReadonlyProfile: true,
                    supportsCallerSessionID: true,
                    supportsSessionResume: true
                )
            )

        case .cursor:
            return AgentProviderDescriptor(
                kind: .cursor,
                displayName: "Cursor Agent",
                shortName: "Cursor Agent",
                automationLabel: "Cursor",
                chip: "CU",
                dotHex: "5cc8ff",
                sortOrder: 7,
                binary: "cursor",
                executables: ["cursor-agent", "cursor", "cursor-cli"],
                aliases: ["cursor", "cursor-agent"],
                launchConfig: AgentLaunchConfig(
                    binary: "cursor",
                    supportedModes: [.local],
                    cloudFallback: .local,
                    launchFlags: [:],
                    resumeStyle: .none,
                    appendModeFlagsOnResume: false
                ),
                supportsInteractivePrompt: false,
                nativeAuthPaths: [".cursor/config.json"],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )

        case .grok:
            return AgentProviderDescriptor(
                kind: .grok,
                displayName: "Grok",
                shortName: "Grok",
                automationLabel: "Grok",
                chip: "GK",
                dotHex: "1d9bf0",
                sortOrder: 8,
                binary: "grok",
                executables: ["grok", "grok-build", "grok-cli"],
                aliases: ["grok", "grok-build", "grok-cli"],
                launchConfig: AgentLaunchConfig(
                    binary: "grok",
                    supportedModes: [.local],
                    cloudFallback: .local,
                    launchFlags: [:],
                    resumeStyle: .flag("--resume"),
                    appendModeFlagsOnResume: false
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )

        case .pi:
            return AgentProviderDescriptor(
                kind: .pi,
                displayName: "Pi",
                shortName: "Pi",
                automationLabel: "Pi",
                chip: "PI",
                dotHex: "b48cff",
                sortOrder: 9,
                binary: "pi",
                executables: ["pi", "pi-cli"],
                aliases: ["pi"],
                launchConfig: AgentLaunchConfig(
                    binary: "pi",
                    supportedModes: [.local],
                    cloudFallback: .local,
                    launchFlags: [:],
                    resumeStyle: .flag("--resume"),
                    appendModeFlagsOnResume: false
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )

        case .hermes:
            return AgentProviderDescriptor(
                kind: .hermes,
                displayName: "Hermes",
                shortName: "Hermes",
                automationLabel: "Hermes",
                chip: "HM",
                dotHex: "ff7e6b",
                sortOrder: 6,
                binary: "hermes",
                executables: ["hermes"],
                aliases: ["hermes"],
                launchConfig: AgentLaunchConfig(
                    binary: "hermes",
                    supportedModes: [.local, .remoteControl],
                    cloudFallback: .remoteControl,
                    launchFlags: [.remoteControl: ["--remote"]],
                    resumeStyle: .flag("--resume"),
                    appendModeFlagsOnResume: true
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )

        case .openClaw:
            return AgentProviderDescriptor(
                kind: .openClaw,
                displayName: "OpenClaw",
                shortName: "OpenClaw",
                automationLabel: "OpenClaw",
                chip: "CL",
                dotHex: "f5a623",
                sortOrder: 10,
                binary: "openclaw",
                executables: ["openclaw", "openclaude"],
                aliases: ["openclaw", "claw"],
                launchConfig: AgentLaunchConfig(
                    binary: "openclaw",
                    supportedModes: [.local],
                    cloudFallback: .local,
                    launchFlags: [:],
                    resumeStyle: .flag("--resume"),
                    appendModeFlagsOnResume: false
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )

        case .openCode:
            return AgentProviderDescriptor(
                kind: .openCode,
                displayName: "OpenCode",
                shortName: "OpenCode",
                automationLabel: "OpenCode",
                chip: "OC",
                dotHex: "56b6c2",
                sortOrder: 11,
                binary: "opencode",
                executables: ["opencode"],
                aliases: ["opencode"],
                launchConfig: AgentLaunchConfig(
                    binary: "opencode",
                    supportedModes: [.local],
                    cloudFallback: .local,
                    launchFlags: [:],
                    resumeStyle: .flag("--resume"),
                    appendModeFlagsOnResume: false
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )

        case .aider:
            return AgentProviderDescriptor(
                kind: .aider,
                displayName: "Aider",
                shortName: "Aider",
                automationLabel: "Aider",
                chip: "AI",
                dotHex: "6ee7b7",
                sortOrder: 12,
                binary: "aider",
                executables: ["aider"],
                aliases: ["aider"],
                launchConfig: AgentLaunchConfig(
                    binary: "aider",
                    supportedModes: [.local],
                    cloudFallback: .local,
                    launchFlags: [:],
                    resumeStyle: .none,
                    appendModeFlagsOnResume: false
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )

        case .gemini:
            return AgentProviderDescriptor(
                kind: .gemini,
                displayName: "Gemini",
                shortName: "Gemini",
                automationLabel: "Gemini",
                chip: "GM",
                dotHex: "8ab4f8",
                sortOrder: 3,
                binary: "gemini",
                executables: ["gemini", "gemini-cli"],
                aliases: ["gemini"],
                launchConfig: AgentLaunchConfig(
                    binary: "gemini",
                    supportedModes: [.local],
                    cloudFallback: .local,
                    launchFlags: [:],
                    resumeStyle: .flag("--resume"),
                    appendModeFlagsOnResume: false,
                    modelFlag: "--model"
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [".gemini/antigravity-cli/brain", ".config/gcloud/application_default_credentials.json"],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )

        case .goose:
            return AgentProviderDescriptor(
                kind: .goose,
                displayName: "Goose",
                shortName: "Goose",
                automationLabel: "Goose",
                chip: "GS",
                dotHex: "f4b400",
                sortOrder: 13,
                binary: "goose",
                executables: ["goose"],
                aliases: ["goose"],
                launchConfig: AgentLaunchConfig(
                    binary: "goose",
                    supportedModes: [.local],
                    cloudFallback: .local,
                    launchFlags: [:],
                    resumeStyle: .subcommand("resume"),
                    appendModeFlagsOnResume: false
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )

        case .antigravity:
            return AgentProviderDescriptor(
                kind: .antigravity,
                displayName: "Antigravity",
                shortName: "Antigravity",
                automationLabel: "Antigravity (agy)",
                chip: "AV",
                dotHex: "3186ff",
                sortOrder: 2,
                binary: "agy",
                executables: ["antigravity", "antigravity-cli", "agy"],
                aliases: ["agy", "antigravity", "ag"],
                launchConfig: AgentLaunchConfig(
                    binary: "agy",
                    supportedModes: [.local, .remoteControl],
                    cloudFallback: .remoteControl,
                    launchFlags: [.remoteControl: ["--remote-control"]],
                    resumeStyle: .flag("--conversation"),
                    appendModeFlagsOnResume: true,
                    modelFlag: "--model",
                    effortFlag: "--effort"
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [".gemini/antigravity-cli/brain", ".config/gcloud/application_default_credentials.json"],
                mcpConfigRelativePath: ".gemini/settings.json",
                historyStoreRelativePaths: [".gemini/antigravity-cli"],
                handoffSkillPrefix: "/handoff",
                defaultWorkerProfile: .edit,
                headlessCapability: .structuredAdapter(
                    enforcesReadonlyProfile: false,
                    supportsCallerSessionID: false,
                    supportsSessionResume: true
                )
            )

        case .kiro:
            return AgentProviderDescriptor(
                kind: .kiro,
                displayName: "Kiro",
                shortName: "Kiro",
                automationLabel: "Kiro",
                chip: "KR",
                dotHex: "8b5cf6",
                sortOrder: 5,
                binary: "kiro",
                executables: ["kiro", "kiro-cli"],
                aliases: ["kiro", "kiro-cli"],
                launchConfig: AgentLaunchConfig(
                    binary: "kiro",
                    supportedModes: [.local],
                    cloudFallback: .local,
                    launchFlags: [:],
                    resumeStyle: .flag("--resume"),
                    appendModeFlagsOnResume: false
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [],
                mcpConfigRelativePath: ".kiro/settings/mcp.json",
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )

        case .copilot:
            return AgentProviderDescriptor(
                kind: .copilot,
                displayName: "GitHub Copilot",
                shortName: "Copilot",
                automationLabel: "Copilot",
                chip: "GH",
                dotHex: "6e7781",
                sortOrder: 4,
                binary: "copilot",
                executables: ["copilot", "copilot-cli", "github-copilot"],
                aliases: ["copilot", "github-copilot", "gh-copilot", "gh"],
                launchConfig: AgentLaunchConfig(
                    binary: "copilot",
                    supportedModes: [.local, .remoteControl],
                    cloudFallback: .remoteControl,
                    launchFlags: [.remoteControl: ["--remote"]],
                    resumeStyle: .flag("--resume"),
                    appendModeFlagsOnResume: true
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [".copilot/config.json", ".copilot/session-store.db"],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [".copilot"],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .structuredAdapter(
                    enforcesReadonlyProfile: true,
                    supportsCallerSessionID: true,
                    supportsSessionResume: true
                )
            )

        case .generic:
            return AgentProviderDescriptor(
                kind: .generic,
                displayName: "Agent",
                shortName: "Agent",
                automationLabel: "Generic",
                chip: "AG",
                dotHex: "9aa0a6",
                sortOrder: 14,
                binary: "agent",
                executables: [],
                aliases: ["generic"],
                launchConfig: AgentLaunchConfig(
                    binary: "agent",
                    supportedModes: [.local],
                    cloudFallback: .local,
                    launchFlags: [:],
                    resumeStyle: .flag("--resume"),
                    appendModeFlagsOnResume: false
                ),
                supportsInteractivePrompt: true,
                nativeAuthPaths: [],
                mcpConfigRelativePath: nil,
                historyStoreRelativePaths: [],
                handoffSkillPrefix: nil,
                defaultWorkerProfile: .edit,
                headlessCapability: .none
            )
        }
    }

    /// All descriptors in `AgentKind.allCases` declaration order.
    public static let all: [AgentProviderDescriptor] = AgentKind.allCases.map(descriptor(for:))

    /// All descriptors ordered by `sortOrder` (for pickers/forms).
    public static let sortedForDisplay: [AgentProviderDescriptor] = all.sorted { $0.sortOrder < $1.sortOrder }

    private static let aliasMap: [String: AgentKind] = {
        var map: [String: AgentKind] = [:]
        for desc in all {
            for alias in desc.aliases {
                map[alias.lowercased()] = desc.kind
            }
            map[desc.binary.lowercased()] = desc.kind
        }
        return map
    }()

    /// Canonical case-insensitive lookup from raw value, binary, alias, or executable name.
    /// Built once from `all`; replaces both `AgentLaunchCommands.kind(from:)` and
    /// `AgentHookInstaller.resolveAgentName(_:)`.
    public static func resolveKind(from raw: String) -> AgentKind? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if let exact = AgentKind(rawValue: lower) {
            return exact
        }
        return aliasMap[lower]
    }
}
