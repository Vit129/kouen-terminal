import Foundation

/// Schedule specification for a Kouen automation.
/// Presets compile to standard 5-field cron expressions via `cronExpression`.
public struct AutomationSchedule: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case manual
        case interval
        case hourly
        case daily
        case weekdays
        case weekly
        case cron
    }

    public var kind: Kind
    public var intervalMinutes: Int?
    public var hour: Int?
    public var minute: Int?
    public var weekday: Int?
    public var cron: String?

    public init(
        kind: Kind,
        intervalMinutes: Int? = nil,
        hour: Int? = nil,
        minute: Int? = nil,
        weekday: Int? = nil,
        cron: String? = nil
    ) {
        self.kind = kind
        self.intervalMinutes = intervalMinutes
        self.hour = hour
        self.minute = minute
        self.weekday = weekday
        self.cron = cron
    }

    public static let manual = AutomationSchedule(kind: .manual)

    public static func interval(_ minutes: Int) -> AutomationSchedule {
        AutomationSchedule(kind: .interval, intervalMinutes: minutes)
    }

    public static func hourly(minute: Int = 0) -> AutomationSchedule {
        AutomationSchedule(kind: .hourly, minute: minute)
    }

    public static func daily(hour: Int = 9, minute: Int = 0) -> AutomationSchedule {
        AutomationSchedule(kind: .daily, hour: hour, minute: minute)
    }

    public static func weekdays(hour: Int = 9, minute: Int = 0) -> AutomationSchedule {
        AutomationSchedule(kind: .weekdays, hour: hour, minute: minute)
    }

    public static func weekly(weekday: Int = 1, hour: Int = 9, minute: Int = 0) -> AutomationSchedule {
        AutomationSchedule(kind: .weekly, hour: hour, minute: minute, weekday: weekday)
    }

    public static func cron(_ expr: String) -> AutomationSchedule {
        AutomationSchedule(kind: .cron, cron: expr)
    }

    /// Standard 5-field cron expression for preset and cron kinds; nil for `.manual` and `.interval`.
    public var cronExpression: String? {
        let m = minute ?? 0
        let h = hour ?? 9
        let d = weekday ?? 1
        switch kind {
        case .manual, .interval:
            return nil
        case .hourly:
            return "\(m) * * * *"
        case .daily:
            return "\(m) \(h) * * *"
        case .weekdays:
            return "\(m) \(h) * * 1-5"
        case .weekly:
            return "\(m) \(h) * * \(d)"
        case .cron:
            return cron
        }
    }

    /// Validates field ranges and required fields (cron syntax itself is validated in KouenCore).
    public func validationError() -> String? {
        switch kind {
        case .manual:
            return nil
        case .interval:
            guard let m = intervalMinutes, m >= 1 else {
                return "Interval must be at least 1 minute"
            }
            return nil
        case .hourly:
            if let m = minute, !(0...59).contains(m) {
                return "Minute must be 0-59"
            }
            return nil
        case .daily, .weekdays:
            if let h = hour, !(0...23).contains(h) {
                return "Hour must be 0-23"
            }
            if let m = minute, !(0...59).contains(m) {
                return "Minute must be 0-59"
            }
            return nil
        case .weekly:
            if let w = weekday, !(0...6).contains(w) {
                return "Weekday must be 0-6"
            }
            if let h = hour, !(0...23).contains(h) {
                return "Hour must be 0-23"
            }
            if let m = minute, !(0...59).contains(m) {
                return "Minute must be 0-59"
            }
            return nil
        case .cron:
            guard let c = cron?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty else {
                return "Cron expression cannot be empty"
            }
            return nil
        }
    }
}

/// Optional execution configuration for an automation.
public struct AutomationOptions: Codable, Sendable, Equatable {
    public var precheckCommand: String?
    public var precheckTimeoutSeconds: Int?
    public var model: String?
    public var effort: String?
    public var workspaceMode: String?
    public var baseBranch: String?
    public var graceSeconds: Int?
    public var sessionMode: String?

    public init(
        precheckCommand: String? = nil,
        precheckTimeoutSeconds: Int? = nil,
        model: String? = nil,
        effort: String? = nil,
        workspaceMode: String? = nil,
        baseBranch: String? = nil,
        graceSeconds: Int? = nil,
        sessionMode: String? = nil
    ) {
        self.precheckCommand = precheckCommand
        self.precheckTimeoutSeconds = precheckTimeoutSeconds
        self.model = model
        self.effort = effort
        self.workspaceMode = workspaceMode
        self.baseBranch = baseBranch
        self.graceSeconds = graceSeconds
        self.sessionMode = sessionMode
    }

    public static let allowedWorkspaceModes = ["current", "worktree"]
    public static let allowedSessionModes = ["fresh", "reuse"]
    public static let defaultPrecheckTimeoutSeconds = 60

    public func clampedTimeout() -> Int {
        min(600, max(1, precheckTimeoutSeconds ?? Self.defaultPrecheckTimeoutSeconds))
    }

    /// Strict token `^[a-z]{1,16}$` because `effort` is typed into a PTY shell line. Which efforts
    /// exist comes from the CLI at runtime (`claude --help`, `agy models`), so no fixed list here.
    public static func isValidEffort(_ s: String) -> Bool {
        (1...16).contains(s.utf8.count) && s.utf8.allSatisfy { $0 >= 0x61 && $0 <= 0x7A }
    }

    /// Strict allowlist `^[A-Za-z0-9._:/-]{1,64}$` because `model` is typed into a PTY shell line.
    public static func isValidModel(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 64 else { return false }
        for scalar in s.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || (v >= 0x30 && v <= 0x39) // 0-9
                || scalar == "." || scalar == "_" || scalar == ":" || scalar == "/" || scalar == "-"
            if !ok { return false }
        }
        return true
    }

    /// Validates a git branch name (1...100 chars, starts with alphanumeric, no `..`, no trailing `/` or `.lock`).
    public static func isValidBranchName(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 100 else { return false }
        guard !s.contains(".."), !s.hasSuffix("/"), !s.hasSuffix(".lock") else { return false }
        guard let first = s.unicodeScalars.first else { return false }
        let firstOk = (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || (first.value >= 0x30 && first.value <= 0x39)
        guard firstOk else { return false }
        for scalar in s.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || (v >= 0x30 && v <= 0x39)
                || scalar == "." || scalar == "_" || scalar == "/" || scalar == "-"
            if !ok { return false }
        }
        return true
    }
}
