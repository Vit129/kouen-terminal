import AppKit
import KouenCore
import KouenIPC
import KouenSettings
import XCTest
@testable import KouenApp

/// Regression tests for immediate chrome repaint when settings colors change
/// through `ThemeService.applySettingsToHosts()` without a daemon snapshot.
@MainActor
final class ThemeServiceChromeRepaintTests: XCTestCase {
    nonisolated(unsafe) private var previousKouenHome: String?
    nonisolated(unsafe) private var tempHome: URL!

    override func setUp() {
        super.setUp()
        previousKouenHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-theme-repaint-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        setenv("KOUEN_HOME", tempHome.path, 1)
    }

    override func tearDown() {
        if let previousKouenHome {
            setenv("KOUEN_HOME", previousKouenHome, 1)
        } else {
            unsetenv("KOUEN_HOME")
        }
        if let tempHome {
            try? FileManager.default.removeItem(at: tempHome)
        }
        super.tearDown()
    }

    func testBackgroundColorChangeViaApplySettingsToHostsRepaintsChrome() async {
        XCTAssertTrue(KouenPaths.settingsURL.path.hasPrefix(tempHome.path), "KOUEN_HOME must be isolated")

        let coord = SessionCoordinator.shared
        let originalSettings = coord.settings
        let originalOpacity = KouenChrome.backgroundOpacity
        let originalBlur = KouenChrome.backgroundBlur
        let originalThemeName = coord.snapshot.themeName
        defer {
            coord.settings = originalSettings
            KouenChrome.update(
                themeName: originalThemeName,
                opacity: originalOpacity,
                blur: originalBlur,
                backgroundHex: originalSettings.customBackgroundHex,
                foregroundHex: originalSettings.customForegroundHex,
                cursorHex: originalSettings.customCursorHex
            )
        }

        coord.settings.customBackgroundHex = "#000000"
        coord.settings.customForegroundHex = "#FFFFFF"
        coord.settings.customCursorHex = "#FFFFFF"
        coord.settings.backgroundOpacity = 1.0

        let wc = MainWindowController()
        guard let window = wc.window else {
            XCTFail("MainWindowController did not create window")
            return
        }
        defer { window.close() }

        let beforeBG = window.backgroundColor?.usingColorSpace(.sRGB)
        XCTAssertNotNil(beforeBG)

        var capturedPayload: SnapshotChangedPayload?
        let observer = NotificationCenter.default.addObserver(
            forName: NotificationBus.shared.snapshotChanged,
            object: nil,
            queue: .main
        ) { note in
            let payload = note.userInfo?["payload"] as? SnapshotChangedPayload
            MainActor.assumeIsolated {
                capturedPayload = payload
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        coord.settings.customBackgroundHex = "#1188CC"
        coord.applySettingsToHosts()

        try? await Task.sleep(nanoseconds: 50_000_000)

        let afterBG = window.backgroundColor?.usingColorSpace(.sRGB)
        XCTAssertNotNil(afterBG)
        if let beforeBG, let afterBG {
            XCTAssertGreaterThan(
                abs(afterBG.blueComponent - beforeBG.blueComponent),
                0.5,
                "Expected window background blue component to update immediately from \(beforeBG) to #1188CC, got \(afterBG)"
            )
            XCTAssertGreaterThan(
                abs(afterBG.greenComponent - beforeBG.greenComponent),
                0.3,
                "Expected window background green component to update immediately from \(beforeBG) to #1188CC, got \(afterBG)"
            )
        }

        XCTAssertNotNil(capturedPayload, "applySettingsToHosts() must post a typed SnapshotChangedPayload")
        XCTAssertEqual(capturedPayload?.revision, coord.snapshot.revision)
        XCTAssertEqual(capturedPayload?.structureChanged, false)
        XCTAssertEqual(capturedPayload?.metadataOnly, true)
        XCTAssertEqual(capturedPayload?.chromeChanged, true)
    }
}
