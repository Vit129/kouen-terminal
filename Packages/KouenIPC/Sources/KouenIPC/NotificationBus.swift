import Foundation

// MARK: - SnapshotChangedPayload

/// Typed payload for the `snapshotChanged` notification, replacing the stringly-typed
/// userInfo dictionary. Consumers read this via `Notification.snapshotPayload`.
public struct SnapshotChangedPayload: Sendable {
    /// IPC revision from the daemon. Used by SessionCoordinator for deduplication.
    public let revision: Int
    /// True when the pane tree structure changed (split/close/switch). Consumers that
    /// rebuild expensive layout should gate on this.
    public let structureChanged: Bool
    /// True when only metadata (agent badges, cwd, status) changed — no pane rebuild needed.
    public let metadataOnly: Bool
    /// True when the active theme or opacity changed and renderers should repaint.
    public let chromeChanged: Bool

    public init(revision: Int, structureChanged: Bool, metadataOnly: Bool, chromeChanged: Bool) {
        self.revision = revision
        self.structureChanged = structureChanged
        self.metadataOnly = metadataOnly
        self.chromeChanged = chromeChanged
    }
}

// MARK: - Notification typed accessor

public extension Notification {
    /// Returns the typed `SnapshotChangedPayload` posted by `NotificationBus`.
    /// Falls back to safe conservative defaults for revision-only pings from DaemonClient
    /// (structureChanged=true, metadataOnly=false) so old-path consumers remain correct.
    var snapshotPayload: SnapshotChangedPayload {
        if let p = userInfo?["payload"] as? SnapshotChangedPayload { return p }
        let revision = userInfo?["revision"] as? Int ?? 0
        return SnapshotChangedPayload(revision: revision, structureChanged: true, metadataOnly: false, chromeChanged: true)
    }
}

// MARK: - NotificationBus

/// @unchecked Sendable: holds only immutable notification names; posts hop to the main queue.
public final class NotificationBus: @unchecked Sendable {
    public static let shared = NotificationBus()

    public let notificationPosted = Notification.Name("KouenNotificationPosted")
    public let tabStatusChanged = Notification.Name("KouenTabStatusChanged")
    public let snapshotChanged = Notification.Name("KouenSnapshotChanged")
    public let tasksChanged = Notification.Name("KouenTasksChanged")
    public let configReloaded = Notification.Name("KouenConfigReloaded")
    /// Posted when an agent's activity state changes (idle↔working↔awaiting).
    /// Used by ScriptRuntime for kouen.events.
    public let agentStateChanged = Notification.Name("KouenAgentStateChanged")
    /// Posted when KouenApp's keep-awake / closed-lid snapshot refreshes.
    public let awakeStatusChanged = Notification.Name("KouenAwakeStatusChanged")

    private init() {}

    public func post(_ notification: AgentNotification) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: self.notificationPosted,
                object: nil,
                userInfo: ["notification": notification]
            )
        }
    }

    /// Post a full typed payload (called by DaemonSyncService and other in-process sources).
    public func postSnapshotChanged(_ payload: SnapshotChangedPayload) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: self.snapshotChanged,
                object: nil,
                userInfo: ["payload": payload, "revision": payload.revision]
            )
        }
    }

    /// Low-level ping from DaemonClient: daemon reports a new revision but we haven't
    /// fetched or applied the snapshot yet. Carries only `revision` so SessionCoordinator
    /// can schedule a sync and deduplicate in-flight requests.
    public func postSnapshotChanged(revision: Int) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: self.snapshotChanged,
                object: nil,
                userInfo: ["revision": revision]
            )
        }
    }

    /// Posted after a script config file is (re)loaded, so `kouen.events.on("configReloaded", ...)`
    /// handlers can react to the load that just happened.
    public func postConfigReloaded() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: self.configReloaded, object: nil)
        }
    }

    /// Posted when an agent's activity state changes. `surfaceID` identifies the pane.
    public func postAgentStateChanged(surfaceID: String, activity: String) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: self.agentStateChanged, object: nil,
                userInfo: ["surfaceID": surfaceID, "activity": activity]
            )
        }
    }
}
