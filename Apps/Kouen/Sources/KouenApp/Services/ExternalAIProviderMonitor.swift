import AppKit
import Foundation

public struct DetectedExternalAIApp: Equatable, Sendable {
    public let displayName: String
    public let bundleIdentifier: String?
    public let processIdentifier: pid_t

    public init(displayName: String, bundleIdentifier: String?, processIdentifier: pid_t) {
        self.displayName = displayName
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
    }
}

/// Observes running external AI provider desktop/IDE apps (`Claude`, `VS Code`,
/// `Cursor`, `ChatGPT`, `Codex`, `Antigravity`, `Zed`, `Windsurf`, `OpenMausBot`).
@MainActor
public final class ExternalAIProviderMonitor {
    public static let assertionKeyPrefix = "provider-app:"

    private static let providerBundlePrefixes = [
        "com.anthropic.claudefordesktop",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.openai.chat",
        "com.openai.codex",
        "com.google.antigravity",
        "dev.zed.Zed",
        "com.exafunction.windsurf",
        "com.openmausbot.app",
    ]

    private static let providerNames = [
        "claude",
        "visual studio code",
        "cursor",
        "chatgpt",
        "codex",
        "antigravity",
        "zed",
        "windsurf",
        "openmausbot",
    ]

    private var workspaceObservers: [NSObjectProtocol] = []
    private let runningAppsProvider: @MainActor () -> [DetectedExternalAIApp]
    private var onChange: (@MainActor ([DetectedExternalAIApp]) -> Void)?

    public init(
        runningAppsProvider: (@MainActor () -> [DetectedExternalAIApp])? = nil
    ) {
        self.runningAppsProvider = runningAppsProvider ?? Self.liveRunningApps
    }

    public func startObserving(onChange: @escaping @MainActor ([DetectedExternalAIApp]) -> Void) {
        self.onChange = onChange
        stopObserving(clearHandler: false)

        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ] {
            workspaceObservers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.notifyCurrent()
                    }
                }
            )
        }
        workspaceObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.notifyCurrent()
                }
            }
        )
        notifyCurrent()
    }

    public func stopObserving() {
        stopObserving(clearHandler: true)
    }

    public func runningProviders() -> [DetectedExternalAIApp] {
        runningAppsProvider().filter {
            Self.isProvider(bundleID: $0.bundleIdentifier, name: $0.displayName)
        }
    }

    public static func isProvider(bundleID: String?, name: String?) -> Bool {
        if let bundleID,
           providerBundlePrefixes.contains(where: { bundleID.hasPrefix($0) }) {
            return true
        }
        if let lower = name?.lowercased(),
           providerNames.contains(lower) {
            return true
        }
        return false
    }

    private func notifyCurrent() {
        onChange?(runningProviders())
    }

    private func stopObserving(clearHandler: Bool) {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsCenter.removeObserver(obs)
            NotificationCenter.default.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        if clearHandler {
            onChange = nil
        }
    }

    private static func liveRunningApps() -> [DetectedExternalAIApp] {
        NSWorkspace.shared.runningApplications.map { app in
            DetectedExternalAIApp(
                displayName: app.localizedName ?? app.bundleIdentifier ?? "App",
                bundleIdentifier: app.bundleIdentifier,
                processIdentifier: app.processIdentifier
            )
        }
    }
}
