import Foundation
import KouenIPC

/// Everything needed to render one Kouen-owned LaunchAgent.
public struct LaunchdJobSpec: Sendable, Equatable {
    public static let labelPrefix = "dev.kouen.job."

    public var label: String
    public var repoPath: String
    public var agent: AgentKind
    public var prompt: String
    public var model: String?
    public var effort: String?
    public var precheckCommand: String?
    public var schedule: AutomationSchedule
    /// launchd starts jobs with a bare PATH, so the job carries its own.
    public var path: String

    public init(
        label: String, repoPath: String, agent: AgentKind, prompt: String,
        model: String? = nil, effort: String? = nil, precheckCommand: String? = nil,
        schedule: AutomationSchedule, path: String
    ) {
        self.label = label
        self.repoPath = repoPath
        self.agent = agent
        self.prompt = prompt
        self.model = model
        self.effort = effort
        self.precheckCommand = precheckCommand
        self.schedule = schedule
        self.path = path
    }

    /// `dev.kouen.job.<slug>-<id8>`; the prefix is NOT `com.vit129.kouen.` because the Jobs list hides that one.
    public static func label(forPrompt prompt: String, id: UUID) -> String {
        var slug = ""
        var lastDash = true
        for scalar in prompt.lowercased().unicodeScalars {
            let v = scalar.value
            if (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) {
                slug.unicodeScalars.append(scalar)
                lastDash = false
            } else if !lastDash {
                slug.append("-")
                lastDash = true
            }
        }
        slug = String(slug.prefix(24))
        while slug.hasSuffix("-") { slug.removeLast() }
        if slug.isEmpty { slug = "job" }
        let id8 = String(id.uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8))
        return labelPrefix + slug + "-" + id8
    }

    /// The single source for every ownership/safety check: `^dev\.kouen\.job\.[a-z0-9][a-z0-9-]{0,62}$`.
    public static func isKouenOwnedLabel(_ label: String) -> Bool {
        guard label.hasPrefix(labelPrefix) else { return false }
        let rest = Array(label.dropFirst(labelPrefix.count).unicodeScalars)
        guard (1...63).contains(rest.count) else { return false }
        func alnum(_ s: Unicode.Scalar) -> Bool {
            (s.value >= 0x61 && s.value <= 0x7A) || (s.value >= 0x30 && s.value <= 0x39)
        }
        guard alnum(rest[0]) else { return false }
        return rest.allSatisfy { alnum($0) || $0 == "-" }
    }
}
