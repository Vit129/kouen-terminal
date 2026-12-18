import AppKit
import SwiftUI
import XCTest
@testable import KouenApp
import KouenCore
import KouenIPC
import KouenSettings

@MainActor
final class SettingsAdvancedKeepAwakeTests: XCTestCase {
    func test_TS_2518_FE_IT_settingsKeepAwakePersistsAndReloadsDaemon() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("kouen-settings-ui-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }
        let settingsFile = tempDir.appendingPathComponent("settings.json")

        let model = SettingsModel()
        var reloadedRequests: [IPCRequest] = []
        let section = SettingsKeepAwakeSection(
            model: model,
            initialStatus: AwakeStatusSnapshot(
                idleSleepHeld: true,
                closedLidLeaseHeld: true,
                kernelSleepDisabled: true,
                hasKernelDrift: false,
                helperState: .ready
            ),
            skipAutoRefresh: true,
            onAwakeSettingsSaved: { updated in
                var s = KouenSettings()
                s.awake = updated
                model.settings = s
                if let data = try? JSONEncoder().encode(s) {
                    try? data.write(to: settingsFile, options: .atomic)
                }
            },
            onAwakeSettingChanged: {
                reloadedRequests.append(.reloadAwakeSettings)
            }
        )

        // Mount section in an AppKit hosting view to ensure zero SwiftUI layout/state crashes
        let hosting = NSHostingView(rootView: Form { section })
        hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        hosting.layoutSubtreeIfNeeded()

        // Mutate AwakeSettings through section's binding pipeline
        section.applyAwakeChange { (awake: inout AwakeSettings) in
            awake.minBatteryPercent = 30
            awake.requireACForClosedLid = true
            awake.thermalCutoff = ThermalCutoffLevel.critical
            awake.closedLidForExternalAIApps = true
        }

        // Allow the Task inside applyAwakeChange to complete
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))

        let decodedData = try Data(contentsOf: settingsFile)
        let reloadedSettings = try JSONDecoder().decode(KouenSettings.self, from: decodedData)
        XCTAssertEqual(reloadedSettings.awake.minBatteryPercent, 30)
        XCTAssertTrue(reloadedSettings.awake.requireACForClosedLid)
        XCTAssertEqual(reloadedSettings.awake.thermalCutoff, ThermalCutoffLevel.critical)
        XCTAssertTrue(reloadedSettings.awake.closedLidForExternalAIApps)
        XCTAssertEqual(reloadedRequests.count, 1)
        if case .reloadAwakeSettings = reloadedRequests.first {
            // expected
        } else {
            XCTFail("Expected .reloadAwakeSettings IPC trigger")
        }
    }
}
