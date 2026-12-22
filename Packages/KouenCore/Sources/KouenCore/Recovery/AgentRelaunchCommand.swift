import Foundation
import KouenIPC

/// Rebuilds the command line of a live agent that has no session ID to resume, so the same
/// command can be run again after a daemon restart.
public enum AgentRelaunchCommand {
    /// Flags of an interactive `agy` that are safe to repeat. Anything else (a prompt,
    /// `--continue`, inline `--settings`) means the command is not repeated.
    private static let agySwitches: Set<String> = [
        "--remote-control", "--dangerously-skip-permissions", "--sandbox", "--no-server", "--hub",
    ]
    private static let agyValueFlags: Set<String> = [
        "--model", "--effort", "--mode", "--agent", "--add-dir", "--project", "--hub-port",
    ]

    /// Shell command that repeats `arguments` (a full argv), or nil when it must not be repeated.
    /// `command` skips the user's shell functions: they already added their flags to this argv,
    /// and would read `claude -n x rc` as a prompt.
    public static func build(kind: AgentKind, arguments: [String]) -> String? {
        let binary = AgentLaunchCommands.binaryName(kind: kind)
        guard let executable = arguments.first,
              URL(fileURLWithPath: executable).lastPathComponent == binary else { return nil }
        let rest = Array(arguments.dropFirst())
        guard !rest.contains(where: { $0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) })
        else { return nil }
        switch kind {
        case .claudeCode: guard isClaudeRemoteControlServer(rest) else { return nil }
        case .antigravity: guard isPlainAgySession(rest) else { return nil }
        default: return nil
        }
        return (["command", binary] + rest.map(AgentLaunchCommands.shellQuoteIfNeeded)).joined(separator: " ")
    }

    /// `claude [-n <name>] rc|remote-control …`
    private static func isClaudeRemoteControlServer(_ arguments: [String]) -> Bool {
        var rest = arguments[...]
        while let flag = rest.first, flag.hasPrefix("-") {
            if flag == "-n" || flag == "--name" {
                rest = rest.dropFirst(2)
            } else if flag.hasPrefix("--name=") {
                rest = rest.dropFirst()
            } else {
                return false
            }
        }
        return rest.first == "rc" || rest.first == "remote-control"
    }

    private static func isPlainAgySession(_ arguments: [String]) -> Bool {
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            if agySwitches.contains(argument) { continue }
            if agyValueFlags.contains(argument) {
                guard rest.popFirst() != nil else { return false }
                continue
            }
            guard let equals = argument.firstIndex(of: "="),
                  agyValueFlags.contains(String(argument[..<equals])) else { return false }
        }
        return true
    }
}
