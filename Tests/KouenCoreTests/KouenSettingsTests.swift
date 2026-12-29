import XCTest
@testable import KouenCore

final class KouenSettingsTests: XCTestCase {
    func test_TS_2400_BE_UT_menuBarIconDefaultsVisibleForExistingSettings() throws {
        XCTAssertTrue(KouenSettings().showMenuBarIcon)
        let legacy = try JSONDecoder().decode(KouenSettings.self, from: Data("{\"sidebarVisible\":false}".utf8))
        XCTAssertTrue(legacy.showMenuBarIcon)
        XCTAssertFalse(legacy.sidebarVisible)
    }

    func test_TS_2401_BE_IT_menuBarIconVisibilityPersistsBothValues() throws {
        try withTemporaryKouenHome { _ in
            for visible in [false, true] {
                var settings = KouenSettings()
                settings.showMenuBarIcon = visible
                try settings.save()
                XCTAssertEqual(KouenSettings.load().showMenuBarIcon, visible)
            }
        }
    }

    private let colorMigrationKey = "KouenColorFidelityMigrationV1"

    func testSidebarOnRightLoadPreservesTrue() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            try Data("""
            { "fontSize": 14, "sidebarOnRight": true }
            """.utf8).write(to: root.appendingPathComponent("settings.json"))

            let settings = KouenSettings.load()
            XCTAssertTrue(settings.sidebarOnRight)
        }
    }

    func testSessionFirstLayoutIsOnUnlessTurnedOff() throws {
        XCTAssertTrue(KouenSettings().sessionFirstLayout)
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            let file = root.appendingPathComponent("settings.json")
            try Data(#"{ "fontSize": 14 }"#.utf8).write(to: file)
            XCTAssertTrue(KouenSettings.load().sessionFirstLayout)
            try Data(#"{ "fontSize": 14, "sessionFirstLayout": false }"#.utf8).write(to: file)
            XCTAssertFalse(KouenSettings.load().sessionFirstLayout, "the old layout stays available")
        }
    }

    func testSidebarVisibleDefaultsToTrue() {
        XCTAssertTrue(KouenSettings().sidebarVisible)
        XCTAssertTrue(KouenSettings.makeDefaults(imported: nil).sidebarVisible)
    }

    func testSidebarVisibleLoadPreservesTrue() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            try Data("""
            { "fontSize": 14, "sidebarVisible": true }
            """.utf8).write(to: root.appendingPathComponent("settings.json"))

            let settings = KouenSettings.load()
            XCTAssertTrue(settings.sidebarVisible)
        }
    }

    func testSidebarVisibleLoadPreservesFalse() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            try Data("""
            { "fontSize": 14, "sidebarVisible": false }
            """.utf8).write(to: root.appendingPathComponent("settings.json"))

            let settings = KouenSettings.load()
            XCTAssertFalse(settings.sidebarVisible)
        }
    }

    func testSidebarWidthDefaultsToNil() {
        XCTAssertNil(KouenSettings().sidebarWidth)
        XCTAssertNil(KouenSettings.makeDefaults(imported: nil).sidebarWidth)
    }

    func testSidebarWidthLoadPreservesUserDragValue() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            try Data("""
            { "fontSize": 14, "sidebarWidth": 275.5 }
            """.utf8).write(to: root.appendingPathComponent("settings.json"))

            let settings = KouenSettings.load()
            XCTAssertEqual(settings.sidebarWidth, 275.5)
        }
    }

    func testSidebarWidthAbsentFromOlderSettingsFileDecodesAsNil() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            try Data("""
            { "fontSize": 14, "sidebarVisible": true }
            """.utf8).write(to: root.appendingPathComponent("settings.json"))

            let settings = KouenSettings.load()
            XCTAssertNil(settings.sidebarWidth, "a settings.json predating this field must load cleanly, not throw/default to a stale width")
        }
    }

    func testSidebarCollapsedOnLaunchDefaultsToFalse() {
        XCTAssertFalse(KouenSettings().sidebarCollapsedOnLaunch)
        XCTAssertFalse(KouenSettings.makeDefaults(imported: nil).sidebarCollapsedOnLaunch)
    }

    func testSidebarCollapsedOnLaunchLoadPreservesTrue() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            try Data("""
            { "fontSize": 14, "sidebarCollapsedOnLaunch": true }
            """.utf8).write(to: root.appendingPathComponent("settings.json"))

            let settings = KouenSettings.load()
            XCTAssertTrue(settings.sidebarCollapsedOnLaunch)
        }
    }

    func testSidebarCollapsedOnLaunchLoadPreservesFalse() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            try Data("""
            { "fontSize": 14, "sidebarCollapsedOnLaunch": false }
            """.utf8).write(to: root.appendingPathComponent("settings.json"))

            let settings = KouenSettings.load()
            XCTAssertFalse(settings.sidebarCollapsedOnLaunch)
        }
    }


    func testOldSettingsWithCustomHexDoNotSilentlyOverrideThemes() throws {
        let data = Data("""
        {
          "fontSize": 17,
          "fontFamily": "JetBrainsMono Nerd Font",
          "defaultShell": "/bin/zsh",
          "defaultCWD": "/tmp",
          "backgroundOpacity": 0.3,
          "customBackgroundHex": "#000000",
          "customForegroundHex": "#ffffff"
        }
        """.utf8)

        let settings = try JSONDecoder().decode(KouenSettings.self, from: data)

        XCTAssertEqual(settings.customBackgroundHex, "#000000")
        XCTAssertEqual(settings.customForegroundHex, "#ffffff")
    }

    func testVividColorsDefaultsToAccurateSRGBWhenMissing() throws {
        XCTAssertFalse(KouenSettings().vividColors)
        XCTAssertEqual(KouenSettings().colorRendering, .accurate)
        XCTAssertFalse(KouenSettings.makeDefaults(imported: nil).vividColors)
        XCTAssertEqual(KouenSettings.makeDefaults(imported: nil).colorRendering, .accurate)

        let legacy = Data("""
        { "fontSize": 14, "customBackgroundHex": "#000000" }
        """.utf8)
        let migrated = try JSONDecoder().decode(KouenSettings.self, from: legacy)
        XCTAssertFalse(migrated.vividColors)
        XCTAssertEqual(migrated.colorRendering, .accurate)
    }

    func testFreshSettingsUseSlimBarCursorByDefault() {
        XCTAssertEqual(KouenSettings().cursorStyle, "bar")
        XCTAssertEqual(KouenSettings.makeDefaults(imported: nil).cursorStyle, "bar")
    }

    // MARK: - Per-event notification gating

    func testNotificationEventDefaultsMatchPriorBehavior() {
        let settings = KouenSettings()
        XCTAssertTrue(settings.isEventEnabled(.agentWaiting))
        XCTAssertTrue(settings.isEventEnabled(.agentFinished))
        XCTAssertTrue(settings.isEventEnabled(.bell))
        // Command-finished stays opt-in, as the standalone toggle was.
        XCTAssertFalse(settings.isEventEnabled(.commandFinished))
    }

    func testSetEventEnabledRoundTripsThroughCoding() throws {
        var settings = KouenSettings()
        settings.setEventEnabled(.bell, false)
        settings.setEventEnabled(.commandFinished, true)

        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: data)

        XCTAssertFalse(decoded.isEventEnabled(.bell))
        XCTAssertTrue(decoded.isEventEnabled(.commandFinished))
        // Untouched events still resolve to their defaults.
        XCTAssertTrue(decoded.isEventEnabled(.agentWaiting))
    }

    func testLegacyCommandFinishedNotificationsMigratesIntoEventMap() throws {
        let legacy = Data("""
        { "fontSize": 14, "commandFinishedNotifications": true }
        """.utf8)
        let migrated = try JSONDecoder().decode(KouenSettings.self, from: legacy)
        XCTAssertTrue(migrated.isEventEnabled(.commandFinished))
        // Other events keep their defaults through the migration.
        XCTAssertTrue(migrated.isEventEnabled(.agentWaiting))
    }

    func testExplicitEventMapWinsOverLegacyCommandFinishedFlag() throws {
        // A user who has already moved to the new map shouldn't have a stale legacy flag override it.
        let blob = Data("""
        { "fontSize": 14, "commandFinishedNotifications": true, "notificationEvents": { "commandFinished": false } }
        """.utf8)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: blob)
        XCTAssertFalse(decoded.isEventEnabled(.commandFinished))
    }

    func testSettingsWithNoNotificationKeysDecodeToDefaults() throws {
        let blob = Data(#"{ "fontSize": 14 }"#.utf8)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: blob)
        XCTAssertTrue(decoded.isEventEnabled(.agentFinished))
        XCTAssertFalse(decoded.isEventEnabled(.commandFinished))
    }

    func testVividColorsLoadMigrationPreservesExplicitChoice() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            try Data("""
            { "fontSize": 14, "vividColors": true }
            """.utf8).write(to: root.appendingPathComponent("settings.json"))

            try withResetColorMigration {
                let settings = KouenSettings.load()
                XCTAssertTrue(settings.vividColors)
                XCTAssertEqual(settings.colorRendering, .vivid)
            }
        }
    }

    func testVividColorsLoadMigrationDefaultsMissingKeyToSRGB() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            try Data("""
            { "fontSize": 14 }
            """.utf8).write(to: root.appendingPathComponent("settings.json"))

            try withResetColorMigration {
                let settings = KouenSettings.load()
                XCTAssertFalse(settings.vividColors)
                XCTAssertEqual(settings.colorRendering, .accurate)
            }
        }
    }

    func testColorRenderingLoadMigrationPreservesExplicitNewChoice() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            try Data("""
            { "fontSize": 14, "colorRendering": "vivid" }
            """.utf8).write(to: root.appendingPathComponent("settings.json"))

            try withResetColorMigration {
                let settings = KouenSettings.load()
                XCTAssertEqual(settings.colorRendering, .vivid)
                XCTAssertTrue(settings.vividColors)
            }
        }
    }

    func testLegacyVividColorsMapsToVividRenderingMode() throws {
        let legacy = Data("""
        { "fontSize": 14, "vividColors": true }
        """.utf8)
        let migrated = try JSONDecoder().decode(KouenSettings.self, from: legacy)

        XCTAssertTrue(migrated.vividColors)
        XCTAssertEqual(migrated.colorRendering, .vivid)
    }

    func testExplicitRenderingModesRoundTripWithLegacyAliases() throws {
        var settings = KouenSettings(colorRendering: .vivid, textRendering: .soft)
        settings.colorGamut = .displayP3

        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: encoded)

        XCTAssertEqual(decoded.colorRendering, .vivid)
        XCTAssertEqual(decoded.colorGamut, .displayP3)
        XCTAssertEqual(decoded.textRendering, .soft)
        XCTAssertTrue(decoded.vividColors)
        XCTAssertFalse(decoded.linearBlending)
    }

    func testNotificationSoundRoundTripsAndDefaultsTrueWhenMissing() throws {
        // Older settings files predate the chime toggle: decoding must default it on
        // (so existing users keep an audible ping), not crash or default off.
        let legacy = Data("""
        { "fontSize": 14, "customBackgroundHex": "#000000" }
        """.utf8)
        let migrated = try JSONDecoder().decode(KouenSettings.self, from: legacy)
        XCTAssertTrue(migrated.notificationSoundEnabled)

        // And an explicit value survives a save/load round-trip.
        var settings = KouenSettings()
        settings.notificationSoundEnabled = false
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: encoded)
        XCTAssertFalse(decoded.notificationSoundEnabled)
    }

    func testSettingsFileWithRemovedMobileAndNotchKeysStillLoads() throws {
        // Settings files written before the mobile bridge and the Agent Notch were removed still
        // hold those keys; the decoder must ignore them and keep every other value.
        let old = Data("""
        { "fontSize": 14, "customBackgroundHex": "#000000", "mobileBridgeEnabled": true,
          "notchVisibilityMode": "off", "notchOpenOnHover": false }
        """.utf8)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: old)
        XCTAssertEqual(decoded.fontSize, 14)
        XCTAssertEqual(decoded.customBackgroundHex, "#000000")
    }

    func testOffMainParserFramePipelineDefaultsOnAndRoundTrips() throws {
        // Now the production default: parse + frame build run off the main thread.
        XCTAssertTrue(KouenSettings().offMainParserFramePipeline)

        // A legacy settings.json with no key gets the fast path on upgrade.
        let legacy = Data("""
        { "fontSize": 14, "customBackgroundHex": "#000000" }
        """.utf8)
        let migrated = try JSONDecoder().decode(KouenSettings.self, from: legacy)
        XCTAssertTrue(migrated.offMainParserFramePipeline, "absent key defaults to on")

        // An explicitly stored `false` is honored as an opt-out.
        let optedOut = Data("""
        { "fontSize": 14, "offMainParserFramePipeline": false }
        """.utf8)
        let decodedOptOut = try JSONDecoder().decode(KouenSettings.self, from: optedOut)
        XCTAssertFalse(decodedOptOut.offMainParserFramePipeline, "explicit false is preserved")

        var settings = KouenSettings()
        settings.offMainParserFramePipeline = false
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: encoded)
        XCTAssertFalse(decoded.offMainParserFramePipeline)
    }

    func testLiveResizeReflowDefaultsOnAndRoundTrips() throws {
        // Real-time (Ghostty-style) resize is the production default.
        XCTAssertTrue(KouenSettings().liveResizeReflow)

        // A legacy settings.json with no key gets real-time resize on upgrade.
        let legacy = Data("""
        { "fontSize": 14, "customBackgroundHex": "#000000" }
        """.utf8)
        let migrated = try JSONDecoder().decode(KouenSettings.self, from: legacy)
        XCTAssertTrue(migrated.liveResizeReflow, "absent key defaults to on")

        // An explicitly stored `false` is honored as an opt-out to defer-to-release.
        let optedOut = Data("""
        { "fontSize": 14, "liveResizeReflow": false }
        """.utf8)
        let decodedOptOut = try JSONDecoder().decode(KouenSettings.self, from: optedOut)
        XCTAssertFalse(decodedOptOut.liveResizeReflow, "explicit false is preserved")

        var settings = KouenSettings()
        settings.liveResizeReflow = false
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: encoded)
        XCTAssertFalse(decoded.liveResizeReflow)
    }

    func testRestoreWindowSizeDefaultsOffAndRoundTrips() throws {
        // New option: opt-in window frame persistence. Default off so existing users
        // keep the centered default-size launch.
        XCTAssertFalse(KouenSettings().restoreWindowSize)

        // A settings file predating the key decodes to the off default.
        let legacy = Data("""
        { "fontSize": 14, "customBackgroundHex": "#000000" }
        """.utf8)
        let migrated = try JSONDecoder().decode(KouenSettings.self, from: legacy)
        XCTAssertFalse(migrated.restoreWindowSize, "absent key defaults to off")

        // An explicit value survives a save/load round-trip.
        var settings = KouenSettings()
        settings.restoreWindowSize = true
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: encoded)
        XCTAssertTrue(decoded.restoreWindowSize)
    }

    func testImportedDefaultsKeepFullColorSet() {
        let imported = ImportedTerminalConfig(
            backgroundHex: "#000000",
            foregroundHex: "#ffffff",
            cursorColorHex: "#cccccc",
            selectionBackgroundHex: "#123456",
            selectionForegroundHex: "#abcdef",
            boldColorHex: "#eeeeee",
            cursorTextHex: "#000000",
            minimumContrast: 1.5,
            paletteHex: ["#111111"] + Array(repeating: nil, count: 15),
            cursorStyle: "bar",
            cursorBlink: false,
            copyOnSelect: true
        )

        let settings = KouenSettings.makeDefaults(imported: imported)

        XCTAssertEqual(settings.customBackgroundHex, "#000000")
        XCTAssertEqual(settings.customForegroundHex, "#ffffff")
        XCTAssertEqual(settings.customCursorHex, "#cccccc")
        // Full terminal parity: selection/bold/cursor-text/palette are kept.
        XCTAssertEqual(settings.selectionBackgroundHex, "#123456")
        XCTAssertEqual(settings.selectionForegroundHex, "#abcdef")
        XCTAssertEqual(settings.boldColorHex, "#eeeeee")
        XCTAssertEqual(settings.cursorTextHex, "#000000")
        XCTAssertEqual(settings.paletteHex[0], "#111111")
        XCTAssertEqual(settings.paletteHex.count, 16)
        XCTAssertEqual(settings.cursorStyle, "bar")
        XCTAssertFalse(settings.cursorBlink)
        XCTAssertTrue(settings.copyOnSelect)
    }

    func testClampedOpacityAllowsFullRangeAboveTinyFloor() {
        // Power-user range: anything from "barely visible" to fully solid is allowed.
        // The 0.05 floor only exists so a slammed-to-zero slider doesn't leave the
        // window completely invisible with no way to find it on screen.
        XCTAssertEqual(KouenSettings.clampedOpacity(0.01), 0.05, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedOpacity(0.05), 0.05, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedOpacity(0.10), 0.10, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedOpacity(0.30), 0.30, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedOpacity(0.85), 0.85, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedOpacity(1.5), 1.0, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedOpacity(-1.0), 0.05, accuracy: 0.001)
    }

    func testClampedBlurStaysInUsefulRange() {
        XCTAssertEqual(KouenSettings.clampedBlur(-5), 0)
        XCTAssertEqual(KouenSettings.clampedBlur(0), 0)
        XCTAssertEqual(KouenSettings.clampedBlur(20), 20)
        XCTAssertEqual(KouenSettings.clampedBlur(100), 100)
        XCTAssertEqual(KouenSettings.clampedBlur(999), 100)
    }

    func testClampedFontSizeStaysInZoomRange() {
        // 8–32 matches the Cmd+/- zoom policy; out-of-range values are footguns
        // (huge → glyph-atlas overflow → invisible text; tiny → multi-hundred-MB grid alloc).
        XCTAssertEqual(KouenSettings.clampedFontSize(0), 8, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedFontSize(1), 8, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedFontSize(8), 8, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedFontSize(16), 16, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedFontSize(32), 32, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedFontSize(999), 32, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedFontSize(-5), 8, accuracy: 0.001)
    }

    func testFontSizeIsClampedAtEveryPersistenceBoundary() throws {
        // init clamps.
        XCTAssertEqual(KouenSettings(fontSize: 999).fontSize, 32, accuracy: 0.001)
        XCTAssertEqual(KouenSettings(fontSize: 1).fontSize, 8, accuracy: 0.001)

        // init(from:) clamps a decoded out-of-range value.
        let huge = try JSONDecoder().decode(KouenSettings.self, from: Data(#"{ "fontSize": 999 }"#.utf8))
        XCTAssertEqual(huge.fontSize, 32, accuracy: 0.001)
        let tiny = try JSONDecoder().decode(KouenSettings.self, from: Data(#"{ "fontSize": 1 }"#.utf8))
        XCTAssertEqual(tiny.fontSize, 8, accuracy: 0.001)
        let negative = try JSONDecoder().decode(KouenSettings.self, from: Data(#"{ "fontSize": -5 }"#.utf8))
        XCTAssertEqual(negative.fontSize, 8, accuracy: 0.001)
    }

    func testLoadClampsRunawayFontSizeAndPaddingAndRewritesOnce() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            let url = root.appendingPathComponent("settings.json")
            // A hand-edited file with a runaway font size and negative padding. load() must clamp
            // and persist the recovered state (the didMutate rewrite path), like the opacity floor.
            try Data(#"{ "fontSize": 999, "windowPaddingX": -10, "windowPaddingY": -3 }"#.utf8).write(to: url)

            let settings = KouenSettings.load()
            XCTAssertEqual(settings.fontSize, 32, accuracy: 0.001)
            XCTAssertEqual(settings.windowPaddingX, 0, accuracy: 0.001)
            XCTAssertEqual(settings.windowPaddingY, 0, accuracy: 0.001)

            // The migrated, clamped state is persisted back to disk.
            let reloaded = try JSONDecoder().decode(KouenSettings.self, from: try Data(contentsOf: url))
            XCTAssertEqual(reloaded.fontSize, 32, accuracy: 0.001)
            XCTAssertEqual(reloaded.windowPaddingX, 0, accuracy: 0.001)
        }
    }

    func testClampedPaddingNeverNegative() {
        XCTAssertEqual(KouenSettings.clampedPadding(-10), 0, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedPadding(0), 0, accuracy: 0.001)
        XCTAssertEqual(KouenSettings.clampedPadding(14), 14, accuracy: 0.001)
        XCTAssertEqual(KouenSettings(windowPaddingX: -5, windowPaddingY: -1).windowPaddingX, 0, accuracy: 0.001)
    }

    func testAgentColorOverridesNormalizeAndFallbackToDefaults() throws {
        let data = Data("""
        {
          "agentColorOverrides": {
            "codex": "12abef",
            "claude-code": "#ffeedd",
            "unknown": "#000000",
            "cursor": "not-a-color"
          }
        }
        """.utf8)

        let settings = try JSONDecoder().decode(KouenSettings.self, from: data)

        XCTAssertEqual(settings.agentColorHex(for: .codex), "#12ABEF")
        XCTAssertEqual(settings.agentColorHex(for: .claudeCode), "#FFEEDD")
        XCTAssertEqual(settings.agentColorHex(for: .cursor), "#5CC8FF")
        XCTAssertNil(settings.agentColorOverrides["unknown"])
    }

    func testResetToImportedConfigResetsVisualFieldsToDefaultsAndPreservesShell() {
        var s = KouenSettings()
        s.defaultShell = "/opt/homebrew/bin/fish"
        s.defaultCWD = "/tmp/work"
        s.backgroundOpacity = 0.42
        s.backgroundBlur = 20
        s.fontSize = 99
        s.customBackgroundHex = "#123456"
        s.paletteHex[0] = "#abcdef"

        s.resetToImportedConfig()

        // Reset lands on the first-run defaults (the memberwise init), not a separate set.
        let defaults = KouenSettings()
        XCTAssertEqual(s.backgroundOpacity, defaults.backgroundOpacity)
        XCTAssertEqual(s.backgroundBlur, defaults.backgroundBlur)
        XCTAssertEqual(s.fontSize, defaults.fontSize)
        XCTAssertNil(s.customBackgroundHex)
        XCTAssertNil(s.paletteHex[0])
        // Behavior fields are untouched.
        XCTAssertEqual(s.defaultShell, "/opt/homebrew/bin/fish")
        XCTAssertEqual(s.defaultCWD, "/tmp/work")
    }

    func testCorruptSettingsAreBackedUpNotOverwritten() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            let url = root.appendingPathComponent("settings.json")
            // A garbage file that exists but can't be decoded: load() must preserve it as `.corrupt`
            // and return in-memory defaults WITHOUT rewriting the original (which would discard the
            // user's real settings the moment a partial write or disk glitch produced bad JSON).
            try Data("{ this is not valid json ".utf8).write(to: url)

            let settings = KouenSettings.load()
            XCTAssertEqual(settings.fontSize, KouenSettings.makeDefaults(imported: nil).fontSize)

            let backup = url.appendingPathExtension("corrupt")
            XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path), "the unreadable file is renamed .corrupt")
            XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), "{ this is not valid json ")
            // The original path must NOT have been recreated with defaults (no silent overwrite).
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "load() must not rewrite the original over the corrupt file")
        }
    }

    func testFontSizeIsKouenOwnedNotImported() {
        // A source terminal's font *size* must not carry over (only the face does), so the
        // Kouen default size wins even when the imported config specifies one.
        let imported = ImportedTerminalConfig(
            fontFamily: "JetBrainsMono Nerd Font",
            fontSize: 17,
            backgroundOpacity: 0.85
        )
        let settings = KouenSettings.makeDefaults(imported: imported)
        XCTAssertEqual(settings.fontFamily, "JetBrainsMono Nerd Font") // face imported
        XCTAssertEqual(settings.fontSize, KouenSettings().fontSize)  // size is the Kouen default
        XCTAssertEqual(settings.backgroundOpacity, 0.85)              // other fields still import
    }

    func testLaunchSetupScriptClosesLogFileHandle() throws {
        let repoDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kouen-proj-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repoDir) }

        let configData = try JSONEncoder().encode(ProjectConfig(setupScript: "true"))
        try configData.write(to: repoDir.appendingPathComponent("kouen.json"))

        let missingWorktree = repoDir.appendingPathComponent("does-not-exist-\(UUID().uuidString)").path
        let logPath = NSTemporaryDirectory() + "kouen-setup-\((missingWorktree as NSString).lastPathComponent).log"
        defer { try? FileManager.default.removeItem(atPath: logPath) }

        let baselineFD = open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(baselineFD, 0)
        close(baselineFD)

        for _ in 0..<5 {
            XCTAssertFalse(ProjectConfig.launchSetupScript(parentRepoPath: repoDir.path, worktreePath: missingWorktree, isTrusted: true))
        }

        let afterFD = open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(afterFD, 0)
        close(afterFD)
        XCTAssertEqual(afterFD, baselineFD, "launchSetupScript must close its log FileHandle without leaking descriptors")
    }

    func testLaunchSetupScriptSuccessWritesLogAndReturnsTrue() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-setup-success-\(UUID().uuidString)", isDirectory: true)
        let repoDir = baseDir.appendingPathComponent("repo", isDirectory: true)
        let worktreeDir = baseDir.appendingPathComponent("wt-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let configData = try JSONEncoder().encode(ProjectConfig(setupScript: "echo ok"))
        try configData.write(to: repoDir.appendingPathComponent("kouen.json"))

        let logPath = NSTemporaryDirectory() + "kouen-setup-\(worktreeDir.lastPathComponent).log"
        defer { try? FileManager.default.removeItem(atPath: logPath) }

        XCTAssertTrue(ProjectConfig.launchSetupScript(parentRepoPath: repoDir.path, worktreePath: worktreeDir.path, isTrusted: true))

        let deadline = Date().addingTimeInterval(2.0)
        var logText = ""
        while Date() < deadline {
            if let content = try? String(contentsOfFile: logPath, encoding: .utf8), content.contains("ok") {
                logText = content
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(logText.contains("ok"), "Expected setup script output 'ok' in log, got: \(logText)")
    }

    func testLaunchSetupScriptKeepsProcessHandleAndTerminatesOnShutdown() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-setup-proc-\(UUID().uuidString)", isDirectory: true)
        let repoDir = baseDir.appendingPathComponent("repo", isDirectory: true)
        let worktreeDir = baseDir.appendingPathComponent("wt-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let configData = try JSONEncoder().encode(ProjectConfig(setupScript: "sleep 30"))
        try configData.write(to: repoDir.appendingPathComponent("kouen.json"))

        let logPath = NSTemporaryDirectory() + "kouen-setup-\(worktreeDir.lastPathComponent).log"
        defer { try? FileManager.default.removeItem(atPath: logPath) }

        let proc = try XCTUnwrap(
            ProjectConfig.launchSetupScriptProcess(parentRepoPath: repoDir.path, worktreePath: worktreeDir.path, isTrusted: true)
        )
        XCTAssertTrue(proc.isRunning)
        XCTAssertGreaterThanOrEqual(ProjectConfig.activeSetupProcessCount, 1)

        ProjectConfig.terminateAllSetupScripts(killGrace: 0.2)
        XCTAssertFalse(proc.isRunning, "terminateAllSetupScripts must stop running setup processes")
        XCTAssertEqual(ProjectConfig.activeSetupProcessCount, 0)
    }

    func testUntrustedSetupScriptDoesNotRunAndTrustInvalidatesOnChange() throws {
        try withTemporaryKouenHome { _ in
            let baseDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("kouen-trust-\(UUID().uuidString)", isDirectory: true)
            let repoDir = baseDir.appendingPathComponent("repo", isDirectory: true)
            let worktreeDir = baseDir.appendingPathComponent("wt", isDirectory: true)
            try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: baseDir) }

            let marker = worktreeDir.appendingPathComponent("ran.txt")
            let config1 = try JSONEncoder().encode(ProjectConfig(setupScript: "touch \(marker.path)"))
            let configURL = repoDir.appendingPathComponent("kouen.json")
            try config1.write(to: configURL)

            // Untrusted by default: launchSetupScript must refuse to run.
            XCTAssertFalse(ProjectConfig.launchSetupScript(parentRepoPath: repoDir.path, worktreePath: worktreeDir.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

            // Trusting records (canonical path, sha256) and allows execution.
            let entry = try ProjectTrustStore.shared.trust(repoPath: repoDir.path)
            XCTAssertTrue(ProjectTrustStore.shared.isTrusted(repoPath: repoDir.path))
            XCTAssertEqual(ProjectTrustStore.shared.list(), [entry])

            XCTAssertTrue(ProjectConfig.launchSetupScript(
                parentRepoPath: repoDir.path,
                worktreePath: worktreeDir.path,
                isTrusted: ProjectTrustStore.shared.isTrusted(repoPath: repoDir.path)
            ))
            XCTAssertTrue(ProjectConfig.waitForAllSetupScripts(timeout: 2.0))
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))

            // Changing kouen.json invalidates trust.
            let config2 = try JSONEncoder().encode(ProjectConfig(setupScript: "echo changed"))
            try config2.write(to: configURL)
            XCTAssertFalse(ProjectTrustStore.shared.isTrusted(repoPath: repoDir.path))

            // Untrust removes the entry.
            XCTAssertTrue(ProjectTrustStore.shared.untrust(repoPath: repoDir.path))
            XCTAssertTrue(ProjectTrustStore.shared.list().isEmpty)
        }
    }

    func testProjectTrustReadOnlyQueriesDoNotBackupCorruptFile() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-trust-corrupt-\(UUID().uuidString)", isDirectory: true)
        let repoDir = baseDir.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let configData = try JSONEncoder().encode(ProjectConfig(setupScript: "echo hi"))
        try configData.write(to: repoDir.appendingPathComponent("kouen.json"))

        let trustURL = baseDir.appendingPathComponent("project-trust.json")
        let lockURL = baseDir.appendingPathComponent("project-trust.json.lock")
        let corruptBackupURL = trustURL.appendingPathExtension("corrupt")
        try Data("{corrupt-json".utf8).write(to: trustURL)

        let store = ProjectTrustStore(fileURL: trustURL, lockURL: lockURL)
        XCTAssertFalse(store.isTrusted(repoPath: repoDir.path))
        XCTAssertTrue(store.list().isEmpty)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: trustURL.path),
            "Read-only trust queries must not move or mutate a corrupt trust store without the file lock"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: corruptBackupURL.path),
            "Read-only trust queries must not create .corrupt backup"
        )
    }

    func testLoadDoesNotCreateSettingsFileWhenAbsent() throws {
        try withTemporaryKouenHome { root in
            let url = root.appendingPathComponent("settings.json")
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

            _ = KouenSettings.load()

            XCTAssertFalse(
                FileManager.default.fileExists(atPath: url.path),
                "load() must be side-effect free when settings.json is absent"
            )
        }
    }

    func testSettingsSaveUsesAdvisoryFileLock() throws {
        try withTemporaryKouenHome { root in
            try KouenPaths.ensureDirectories()
            let lockURL = KouenPaths.settingsLockURL
            let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            XCTAssertGreaterThanOrEqual(fd, 0)
            XCTAssertEqual(flock(fd, LOCK_EX), 0)

            let saveStarted = DispatchSemaphore(value: 0)
            let saveFinished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                var s = KouenSettings()
                s.fontSize = 19
                saveStarted.signal()
                try? s.save()
                saveFinished.signal()
            }

            saveStarted.wait()
            // While we hold LOCK_EX on settings.json.lock, save() must block and not overwrite settings.json.
            let didFinishEarly = saveFinished.wait(timeout: .now() + 0.05) == .success
            XCTAssertFalse(didFinishEarly, "save() must block while advisory lock is held")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("settings.json").path))

            flock(fd, LOCK_UN)
            close(fd)

            XCTAssertEqual(saveFinished.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(KouenSettings.load().fontSize, 19, accuracy: 0.001)
        }
    }

    private func withTemporaryKouenHome(_ body: (URL) throws -> Void) throws {
        let previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        let root = URL(fileURLWithPath: "/tmp/kouen-settings-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

    private func withResetColorMigration(_ body: () throws -> Void) throws {
        let previousValue = UserDefaults.standard.object(forKey: colorMigrationKey)
        UserDefaults.standard.removeObject(forKey: colorMigrationKey)
        defer {
            if let previousValue {
                UserDefaults.standard.set(previousValue, forKey: colorMigrationKey)
            } else {
                UserDefaults.standard.removeObject(forKey: colorMigrationKey)
            }
        }
        try body()
    }
}
