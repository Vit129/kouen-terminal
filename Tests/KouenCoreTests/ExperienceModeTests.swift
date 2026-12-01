import XCTest
@testable import KouenCore

/// Covers the prefix and status-line settings and the migration of settings files written when
/// Kouen still had experience modes. Old files must keep loading whatever mode they name.
final class ExperienceModeTests: XCTestCase {
    private func decode(_ json: String) throws -> KouenSettings {
        try JSONDecoder().decode(KouenSettings.self, from: Data(json.utf8))
    }

    func testFreshInstallPrefixOffStatusLineOn() {
        XCTAssertFalse(KouenSettings().prefixKeyEnabled)
        XCTAssertNil(KouenSettings().effectivePrefixKey)
        XCTAssertEqual(KouenSettings().effectiveStatusLineEnabled, KouenSettings().showStatusLine)
    }

    func testPrefixKeyArmedOnlyWhenEnabled() {
        XCTAssertEqual(KouenSettings(prefixKey: "ctrl-b", prefixKeyEnabled: true).effectivePrefixKey, "ctrl-b")
        XCTAssertNil(KouenSettings(prefixKey: "ctrl-b", prefixKeyEnabled: false).effectivePrefixKey)
        // Enabled but a blanked key → disabled (fixes the old fall-back-to-Ctrl-A bug).
        XCTAssertNil(KouenSettings(prefixKey: "", prefixKeyEnabled: true).effectivePrefixKey)
        XCTAssertNil(KouenSettings(prefixKey: "   ", prefixKeyEnabled: true).effectivePrefixKey)
    }

    func testLegacyFileWithoutPrefixOrModeDecodesPrefixOff() throws {
        // Pre-modes file: no experienceMode, no prefix key. The old "Auto" meant Off now.
        let legacy = #"{"fontSize":16,"fontFamily":"Menlo","defaultShell":"/bin/zsh","defaultCWD":"/Users/x","transparentTitlebar":true,"sidebarVisible":true,"backgroundOpacity":0.6,"backgroundBlur":16,"windowPaddingX":14,"windowPaddingY":14,"prefixKey":"ctrl-a","scrollbackLines":10000,"cursorStyle":"block","cursorBlink":true,"copyOnSelect":true,"paletteHex":[null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null],"agentColorOverrides":{},"systemNotificationsEnabled":true,"notificationSoundEnabled":true,"vividColors":true,"linearBlending":false,"applyThemeToTerminalOutput":false,"ligatures":true,"showStatusLine":true}"#
        let settings = try decode(legacy)
        XCTAssertFalse(settings.prefixKeyEnabled)
        XCTAssertNil(settings.effectivePrefixKey)
    }

    func testLegacyModeNamesAllDecodeAndAutoPrefixIsOff() throws {
        for mode in ["plain", "persistent", "tmux", "agent", "somethingNew"] {
            let settings = try decode(#"{"experienceMode":"\#(mode)"}"#)
            XCTAssertFalse(settings.prefixKeyEnabled, "mode \(mode) alone must load with the prefix Off")
        }
    }

    func testExplicitPrefixChoiceWinsOverLegacyMode() throws {
        XCTAssertTrue(try decode(#"{"experienceMode":"plain","prefixKeyEnabled":true}"#).prefixKeyEnabled)
        XCTAssertFalse(try decode(#"{"experienceMode":"tmux","prefixKeyEnabled":false}"#).prefixKeyEnabled)
    }

    func testNonBoolPrefixValueLoadsAsOff() throws {
        // The old tri-state's "auto" was stored as a string. It must not fail the whole file.
        XCTAssertFalse(try decode(#"{"prefixKeyEnabled":"auto"}"#).prefixKeyEnabled)
        XCTAssertFalse(try decode(#"{"prefixKeyEnabled":null}"#).prefixKeyEnabled)
    }

    func testLegacyUmbrellaFillsPrefixAndStatusLine() throws {
        // Umbrella off → both off, even for a file that named the Full mode.
        let off = try decode(#"{"experienceMode":"tmux","kouenControlsEnabled":false}"#)
        XCTAssertFalse(off.prefixKeyEnabled)
        XCTAssertFalse(off.effectiveStatusLineEnabled)

        // Older umbrella key on an Agent file → prefix on.
        XCTAssertTrue(try decode(#"{"experienceMode":"agent","tmuxControlsEnabled":true}"#).prefixKeyEnabled)

        // A finer prefix choice beats the umbrella for the prefix only.
        let mixed = try decode(#"{"kouenControlsEnabled":true,"prefixKeyEnabled":false}"#)
        XCTAssertFalse(mixed.prefixKeyEnabled)
        XCTAssertTrue(mixed.effectiveStatusLineEnabled)
    }

    func testGranularOverridesSurviveRoundTrip() throws {
        let settings = KouenSettings(prefixKeyEnabled: true, statusLineEnabled: false)
        let decoded = try JSONDecoder().decode(KouenSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(decoded.prefixKeyEnabled)
        XCTAssertEqual(decoded.statusLineEnabled, false)
        XCTAssertNotNil(decoded.effectivePrefixKey)
        XCTAssertFalse(decoded.effectiveStatusLineEnabled)
    }

    func testPlainFileWithNoExplicitToggleShowsStatusLine() throws {
        // statusLineEnabled absent → falls back to showStatusLine (default true), so the band stays visible.
        let s = try decode(#"{"experienceMode":"plain","showStatusLine":true}"#)
        XCTAssertNil(s.statusLineEnabled)
        XCTAssertTrue(s.effectiveStatusLineEnabled)
    }

    func testExplicitlyDisabledLegacyStatusLineStaysHidden() throws {
        let s = try decode(#"{"experienceMode":"plain","showStatusLine":false}"#)
        XCTAssertFalse(s.effectiveStatusLineEnabled)
    }

    func testEncodedSettingsDoNotContainExperienceMode() throws {
        let json = String(decoding: try JSONEncoder().encode(KouenSettings()), as: UTF8.self)
        XCTAssertFalse(json.contains("\"experienceMode\""))
        XCTAssertFalse(json.contains("\"kouenControlsEnabled\""))
        XCTAssertTrue(json.contains("\"prefixKeyEnabled\":false"))
    }
}
