import KouenCore
import KouenSettings
import XCTest
@testable import KouenApp

/// `snapshotChanged` skips the chrome repaint when the signature is unchanged, so every color
/// setting the chrome palette is resolved from must be part of the signature.
@MainActor
final class ChromeSignatureTests: XCTestCase {
    private func signature(_ settings: KouenSettings) -> MainSplitViewController.ChromeSignature {
        .make(settings: settings, themeName: "Theme", isDark: true, appearanceName: nil)
    }

    func testCustomCanvasColorsChangeTheSignature() {
        let base = KouenSettings()
        let edits: [(String, WritableKeyPath<KouenSettings, String?>)] = [
            ("background", \.customBackgroundHex),
            ("foreground", \.customForegroundHex),
            ("cursor", \.customCursorHex),
        ]
        for (name, keyPath) in edits {
            var edited = base
            edited[keyPath: keyPath] = "#123456"
            XCTAssertNotEqual(signature(base), signature(edited), "custom \(name) must repaint the chrome")
        }
    }

    func testDividerHexChangesTheSignature() {
        let base = KouenSettings()
        var edited = base
        edited.dividerHex = "#445566"
        XCTAssertNotEqual(signature(base), signature(edited), "dividerHex must repaint the chrome")
    }

    func testAgentColorOverridesChangeTheSignature() {
        let base = KouenSettings()
        var edited = base
        edited.agentColorOverrides = ["codex": "#445566"]
        XCTAssertNotEqual(signature(base), signature(edited), "agent colors must repaint the tab bar and sidebar")
    }

    func testUnrelatedSettingKeepsTheSignature() {
        let base = KouenSettings()
        var edited = base
        edited.fontSize = base.fontSize + 1
        XCTAssertEqual(signature(base), signature(edited))
    }
}
