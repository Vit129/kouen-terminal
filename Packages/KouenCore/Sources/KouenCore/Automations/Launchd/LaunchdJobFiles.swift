import Foundation
import KouenIPC

/// Pure renderers for the plist and the wrapper script of a launchd job.
public enum LaunchdJobFiles {
    /// Single-quote shell quoting.
    static func q(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Headless (non-interactive) command per agent. Flags verified locally 2026-12-02:
    /// - `claude --help`: `-p, --print` (print response and exit), `--model <model>`, `--effort <level>`
    /// - `codex exec --help`: `codex exec [OPTIONS] [PROMPT]`, `-m, --model <MODEL>`, `-c, --config <key=value>`
    /// - `agy --help`: `-p` (alias for `--print`: single prompt non-interactively), `--model`, `--effort`
    /// gemini is not installed here, so its headless flag is unverified and it returns nil.
    /// No permission-bypass flags are added: a headless agent may block on tool approvals.
    /// The prompt is read from `promptFile`, never inlined into the script.
    public static func headlessCommand(agent: AgentKind, promptFile: String, model: String?, effort: String?) -> String? {
        let prompt = "\"$(cat \(q(promptFile)))\""
        func opt(_ v: String?) -> String? { (v?.isEmpty == false) ? v : nil }
        var parts: [String]
        switch agent {
        case .claudeCode:
            parts = ["claude", "-p", prompt]
            if let m = opt(model) { parts += ["--model", q(m)] }
            if let e = opt(effort) { parts += ["--effort", q(e)] }
        case .antigravity:
            parts = ["agy", "-p", prompt]
            if let m = opt(model) { parts += ["--model", q(m)] }
            if let e = opt(effort) { parts += ["--effort", q(e)] }
        case .codex:
            parts = ["codex", "exec", prompt]
            if let m = opt(model) { parts += ["-m", q(m)] }
            if let e = opt(effort) { parts += ["-c", q("model_reasoning_effort=" + e)] }
        default:
            return nil
        }
        return parts.joined(separator: " ")
    }

    public static func plist(for spec: LaunchdJobSpec, scriptPath: String, logPath: String) -> Data {
        var dict: [String: Any] = [
            "Label": spec.label,
            "ProgramArguments": ["/bin/sh", scriptPath],
            "WorkingDirectory": spec.repoPath,
            "RunAtLoad": false,
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
            "EnvironmentVariables": ["PATH": spec.path],
        ]
        if case .success(let mapping) = LaunchdCalendar.mapping(for: spec.schedule) {
            switch mapping {
            case .none:
                break
            case .interval(let seconds):
                dict["StartInterval"] = seconds
            case .calendar(let entries):
                dict["StartCalendarInterval"] = entries.count == 1 ? entries[0] as Any : entries as Any
            }
        }
        // Serializing a dictionary of plain plist types cannot fail.
        return (try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)) ?? Data()
    }

    /// Returns nil when the agent has no verified headless command.
    public static func script(for spec: LaunchdJobSpec, promptFile: String, runNowFile: String) -> String? {
        guard let command = headlessCommand(agent: spec.agent, promptFile: promptFile, model: spec.model, effort: spec.effort) else {
            return nil
        }
        var lines = [
            "#!/bin/sh",
            "cd \(q(spec.repoPath)) || exit 1",
            "echo \"[$(date '+%Y-%m-%d %H:%M:%S')] \"\(q(spec.label))\" start\"",
        ]
        if let pre = spec.precheckCommand, !pre.isEmpty {
            // The run-now sentinel is how "Run now" skips the precheck.
            // shortcut: precheck has no timeout in launchd (macOS has no timeout(1)); upgrade with a perl alarm wrapper if a precheck can hang.
            lines.append("if [ -f \(q(runNowFile)) ]; then rm -f \(q(runNowFile)); elif ! ( \(pre) ) >/dev/null 2>&1; then echo \"skipped: precheck failed\"; exit 0; fi")
        }
        lines.append("exec \(command)")
        return lines.joined(separator: "\n") + "\n"
    }
}
