import AppKit
import KouenIPC

/// Only a session that needs the user gets a coloured dot. Every other state stays unmarked, so the
/// dots that are left mean "look here".
enum NeedsUserMark {
    @MainActor
    static func color(for status: TabStatus) -> NSColor? {
        switch status {
        case .waiting: KouenDesign.chrome.waiting
        case .error: KouenDesign.chrome.danger
        case .idle, .running, .done: nil
        }
    }

    /// An agent's icon is dimmed while the agent has nothing to do.
    static func iconOpacity(for status: TabStatus) -> Double {
        switch status {
        case .idle, .done: 0.5
        case .running, .waiting, .error: 1
        }
    }

    static func help(for status: TabStatus) -> String {
        switch status {
        case .idle: "idle"
        case .running: "working"
        case .done: "finished"
        case .waiting: "waiting for you"
        case .error: "failed"
        }
    }
}
