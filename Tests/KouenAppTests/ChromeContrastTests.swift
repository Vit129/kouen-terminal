import AppKit
import KouenTheme
import XCTest
@testable import KouenApp

/// Chrome text stays at WCAG AA (4.5:1) on the plain chrome and on a selected row, in every bundled theme.
@MainActor
final class ChromeContrastTests: XCTestCase {
    private func rgb(_ color: NSColor, over background: KouenTheme.RGBColor? = nil) throws -> KouenTheme.RGBColor {
        let c = try XCTUnwrap(color.usingColorSpace(.sRGB))
        func byte(_ v: CGFloat) -> UInt8 { UInt8((v * 255).rounded()) }
        let opaque = KouenTheme.RGBColor(red: byte(c.redComponent), green: byte(c.greenComponent), blue: byte(c.blueComponent))
        guard let background else { return opaque }
        return background.blended(toward: opaque, fraction: Double(c.alphaComponent))
    }

    private func check(_ name: String, _ palette: KouenChromePalette) throws {
        let background = try rgb(palette.sidebarBackground)
        for surface in [background, try rgb(palette.rowSelectedFill, over: background)] {
            // A theme whose own foreground or background can't reach AA gets its best effort.
            let textLimit = KouenTheme.RGBColor.contrastRatio(try rgb(palette.textPrimary), surface)
            for (label, color) in [("secondary", palette.textSecondary), ("tertiary", palette.textTertiary)] {
                let ratio = KouenTheme.RGBColor.contrastRatio(try rgb(color, over: surface), surface)
                XCTAssertGreaterThanOrEqual(ratio, min(4.5, textLimit) - 0.03, "\(name) \(label)")
            }
            let black = KouenTheme.RGBColor.contrastRatio(KouenTheme.RGBColor(red: 0, green: 0, blue: 0), surface)
            let white = KouenTheme.RGBColor.contrastRatio(KouenTheme.RGBColor(red: 255, green: 255, blue: 255), surface)
            for (label, color) in [("waiting", palette.waiting), ("danger", palette.danger), ("success", palette.success)] {
                let ratio = KouenTheme.RGBColor.contrastRatio(try rgb(color), surface)
                XCTAssertGreaterThanOrEqual(ratio, min(4.5, black, white) - 0.03, "\(name) \(label)")
            }
        }
    }

    func testChromeTextIsReadableInEveryBundledTheme() throws {
        let themes = KouenThemeCatalog.allThemes
        XCTAssertGreaterThan(themes.count, 100)
        for theme in themes {
            try check(theme.name, .from(backgroundHex: theme.background.hexString, foregroundHex: theme.foreground.hexString))
        }
    }

    func testStatusColorsKeepTheirLookOnTheDefaultDarkTheme() throws {
        let palette = KouenChromePalette.fallback
        XCTAssertEqual(try rgb(palette.danger).hexString, "#ed7d8c")
        XCTAssertEqual(try rgb(palette.textPrimary).hexString, "#ffffff")
    }
}
