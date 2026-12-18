import Foundation
import XCTest
@testable import KouenCore
import KouenIPC
import KouenSettings

final class KouenSettingsAwakeMigrationTests: XCTestCase {
    func test_TS_2509_BE_BL_legacySettingsDecodeAndOneTimeUserDefaultsMigration() throws {
        // 1. Legacy settings.json without `awake` key decodes cleanly with new defaults.
        let legacyJSON = Data("{\"fontSize\":15}".utf8)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: legacyJSON)
        XCTAssertTrue(decoded.awake.autoAwakeOnActiveWork)
        XCTAssertTrue(decoded.awake.closedLidEnabled)
        XCTAssertTrue(decoded.awake.keepAwakeForExternalAIApps)
        XCTAssertFalse(decoded.awake.closedLidForExternalAIApps)
        XCTAssertEqual(decoded.awake.minBatteryPercent, 20)
        XCTAssertFalse(decoded.awake.didMigrateLegacyDefaults)

        // 2. Absent `KouenClosedLidAwake` must NOT turn `closedLidEnabled` into `false`.
        let suiteName = "KouenSettingsAwakeMigrationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (absentMigrated, changedAbsent) = AwakeSettingsMigration.migrate(settings: decoded, defaults: defaults)
        XCTAssertTrue(changedAbsent)
        XCTAssertTrue(absentMigrated.awake.closedLidEnabled)
        XCTAssertTrue(absentMigrated.awake.keepAwakeForExternalAIApps)
        XCTAssertTrue(absentMigrated.awake.didMigrateLegacyDefaults)

        // 3. Explicit legacy choices migrate once and never overwrite subsequent user edits.
        defaults.set(false, forKey: AwakeSettingsMigration.legacyExternalKeepAwakeKey)
        defaults.set(false, forKey: AwakeSettingsMigration.legacyClosedLidKey)
        let (explicitMigrated, changedExplicit) = AwakeSettingsMigration.migrate(settings: KouenSettings(), defaults: defaults)
        XCTAssertTrue(changedExplicit)
        XCTAssertFalse(explicitMigrated.awake.keepAwakeForExternalAIApps)
        XCTAssertFalse(explicitMigrated.awake.closedLidEnabled)
        XCTAssertTrue(explicitMigrated.awake.didMigrateLegacyDefaults)

        var userEdited = explicitMigrated
        userEdited.awake.closedLidEnabled = true
        let (secondPass, changedSecond) = AwakeSettingsMigration.migrate(settings: userEdited, defaults: defaults)
        XCTAssertFalse(changedSecond)
        XCTAssertTrue(secondPass.awake.closedLidEnabled)

        // 4. Persisting via KouenSettings.save() & load() preserves awake values.
        try withTemporaryKouenHome { _ in
            var saved = KouenSettings()
            saved.awake.minBatteryPercent = 30
            saved.awake.closedLidForExternalAIApps = true
            try saved.save()
            let reloaded = KouenSettings.load()
            XCTAssertEqual(reloaded.awake.minBatteryPercent, 30)
            XCTAssertTrue(reloaded.awake.closedLidForExternalAIApps)
        }
    }

    private func withTemporaryKouenHome(_ body: (URL) throws -> Void) throws {
        let previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-awake-settings-\(UUID().uuidString.prefix(8))", isDirectory: true)
        setenv("KOUEN_HOME", root.path, 1)
        defer {
            if let previousHome {
                setenv("KOUEN_HOME", previousHome, 1)
            } else {
                unsetenv("KOUEN_HOME")
            }
            try? FileManager.default.removeItem(at: root)
        }
        try body(root)
    }
}
