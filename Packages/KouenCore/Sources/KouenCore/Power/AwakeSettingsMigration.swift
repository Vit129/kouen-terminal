import Foundation
import KouenIPC
import KouenSettings

/// One-time migration from legacy `AIProviderAwakeService` `UserDefaults` keys into
/// `KouenSettings.awake` (`settings.json`), honoring absence vs explicit `false`.
public enum AwakeSettingsMigration {
    public static let legacyExternalKeepAwakeKey = "KouenKeepAwakeForAIProviders"
    public static let legacyClosedLidKey = "KouenClosedLidAwake"

    /// Pure migration helper so tests can verify against an isolated `UserDefaults` suite.
    /// Returns `(updatedSettings, didChange)`.
    public static func migrate(settings: KouenSettings, defaults: UserDefaults = .standard) -> (KouenSettings, Bool) {
        guard !settings.awake.didMigrateLegacyDefaults else {
            return (settings, false)
        }
        var updated = settings
        // Use `object(forKey:) as? Bool` rather than `.bool(forKey:)` so an absent
        // `KouenClosedLidAwake` does not override the new `closedLidEnabled = true` default.
        if let storedExternal = defaults.object(forKey: legacyExternalKeepAwakeKey) as? Bool {
            updated.awake.keepAwakeForExternalAIApps = storedExternal
        }
        if let storedClosedLid = defaults.object(forKey: legacyClosedLidKey) as? Bool {
            updated.awake.closedLidEnabled = storedClosedLid
        }
        updated.awake.didMigrateLegacyDefaults = true
        return (updated, true)
    }

    @discardableResult
    public static func migrateIfNeeded(defaults: UserDefaults = .standard) -> KouenSettings {
        let current = KouenSettings.load()
        let (updated, changed) = migrate(settings: current, defaults: defaults)
        if changed {
            do { try updated.save() }
            catch { fputs("Kouen: failed to persist migrated awake settings — \(error)\n", kouenStderr) }
        }
        return updated
    }
}
