import AppKit
import KouenTerminalKit
import KouenTheme

@MainActor
struct KouenChromePalette {
    let isDark: Bool
    let terminalBackground: NSColor
    let sidebarBackground: NSColor
    let surfaceElevated: NSColor
    let border: NSColor
    let borderStrong: NSColor
    /// Clearly-visible separator between split panes — higher opacity than `border`
    /// so the seam between two terminals reads as an intentional boundary.
    let paneDivider: NSColor
    let accent: NSColor
    let accentSoft: NSColor
    /// Stroke color for keyboard-focus rings and the active-pane border. Consumers
    /// apply their own alpha; this carries the hue.
    let focusRing: NSColor
    let textPrimary: NSColor
    let textSecondary: NSColor
    let textTertiary: NSColor
    let rowSelectedFill: NSColor
    let rowHoverFill: NSColor
    let iconHoverFill: NSColor
    let waiting: NSColor
    let danger: NSColor
    let success: NSColor
    let idleStatus: NSColor

    /// Divider hairline on dark themes when the user hasn't set a custom `dividerHex`: a quiet
    /// near-background line. Shared by the renderer (`MainSplitViewController.resolvedDividerColor`)
    /// and the Settings divider swatch so they never drift.
    static let defaultDarkDividerHex = "#1E1E1E"

    static let fallback = KouenChromePalette.from(
        backgroundHex: ThemeManager.defaultBaselineBackgroundHex,
        foregroundHex: ThemeManager.defaultBaselineForegroundHex,
        cursorHex: ThemeManager.defaultBaselineForegroundHex
    )

    /// Build a palette directly from explicit hex strings (used when the user has
    /// set `background`/`foreground` in their terminal config — we want to honor
    /// the exact black-and-white look rather than a named theme's tinted palette).
    static func from(backgroundHex: String, foregroundHex: String, cursorHex: String? = nil, opacity: CGFloat = 1) -> KouenChromePalette {
        let background = color(from: backgroundHex)
        let foreground = color(from: foregroundHex)
        let accent = cursorHex.map { color(from: $0) } ?? blend(foreground, toward: NSColor(srgbRed: 0.55, green: 0.7, blue: 1.0, alpha: 1), fraction: 0.3)
        // A pleasant default ANSI-ish set derived from the bg/fg luminance.
        let waiting = NSColor(srgbRed: 0.51, green: 0.69, blue: 0.96, alpha: 1)
        let danger = NSColor(srgbRed: 0.93, green: 0.49, blue: 0.55, alpha: 1)
        let success = NSColor(srgbRed: 0.59, green: 0.83, blue: 0.55, alpha: 1)
        let idle = blend(foreground, toward: background, fraction: 0.55)
        return build(
            background: background,
            foreground: foreground,
            accent: accent,
            waiting: waiting,
            danger: danger,
            success: success,
            idle: idle,
            opacity: opacity
        )
    }

    private static func build(
        background: NSColor,
        foreground: NSColor,
        accent: NSColor,
        waiting: NSColor,
        danger: NSColor,
        success: NSColor,
        idle: NSColor,
        opacity: CGFloat = 1
    ) -> KouenChromePalette {
        let isDark = perceivedBrightness(of: background) < 0.5
        // One consistent surface: the chrome (sidebar, tab strip, status line, overlays)
        // paints the *exact* terminal background — no lift — so the whole window reads as
        // a single flat canvas with no seam around the terminal pane. Interaction states
        // (active/hover tabs, selected rows) still stand out because they blend this base
        // toward `foreground`; resting chrome is identical to the terminal.
        let sidebar = background
        // Light themes need firmer separation/fills — at the dark-mode alphas the
        // borders and hover states are effectively invisible on a bright surface.
        let elevated = foreground.withAlphaComponent(isDark ? 0.07 : 0.08)

        // When the window is transparent, chrome text at reduced alpha becomes invisible
        // against bright wallpapers. Boost alpha proportional to transparency.
        let alphaBoost = 1 - min(1, max(0, opacity))  // 0 when opaque, up to 1 when fully transparent
        // Small chrome text must stay readable in every theme, on the plain chrome and on a
        // selected row: alphas rise, and status colors shift, only when needed.
        let selectedRow = blend(background, toward: foreground, fraction: isDark ? 0.08 : 0.10)
        let surfaces = [rgb(background), rgb(selectedRow)]
        let text = rgb(foreground)
        func textAlpha(ratio: Double, minimum: Double) -> Double {
            surfaces.reduce(minimum) { max($0, text.opacity(over: $1, ratio: ratio, minimum: minimum)) }
        }
        func readable(_ status: NSColor) -> NSColor {
            color(from: surfaces.reduce(rgb(status)) { $0.ensuringContrast(against: $1, ratio: 4.5) }.hexString)
        }
        let secondaryAlpha = min(1.0, textAlpha(ratio: 6, minimum: 0.66) + alphaBoost * 0.34)
        let tertiaryAlpha = min(1.0, textAlpha(ratio: 4.5, minimum: 0.40) + alphaBoost * 0.60)

        return KouenChromePalette(
            isDark: isDark,
            terminalBackground: background,
            sidebarBackground: sidebar,
            surfaceElevated: elevated,
            border: foreground.withAlphaComponent(isDark ? 0.07 : 0.14),
            borderStrong: foreground.withAlphaComponent(isDark ? 0.12 : 0.20),
            paneDivider: foreground.withAlphaComponent(isDark ? 0.28 : 0.35),
            accent: accent,
            accentSoft: accent.withAlphaComponent(0.16),
            focusRing: accent,
            textPrimary: foreground,
            textSecondary: foreground.withAlphaComponent(secondaryAlpha),
            textTertiary: foreground.withAlphaComponent(tertiaryAlpha),
            rowSelectedFill: foreground.withAlphaComponent(isDark ? 0.08 : 0.10),
            rowHoverFill: foreground.withAlphaComponent(isDark ? 0.045 : 0.065),
            iconHoverFill: foreground.withAlphaComponent(isDark ? 0.08 : 0.10),
            waiting: readable(waiting),
            danger: readable(danger),
            success: readable(success),
            idleStatus: idle
        )
    }

    private static func color(from hex: String) -> NSColor {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return .white
        }
        let r = CGFloat((value >> 16) & 0xff) / 255
        let g = CGFloat((value >> 8) & 0xff) / 255
        let b = CGFloat(value & 0xff) / 255
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    private static func rgb(_ color: NSColor) -> KouenTheme.RGBColor {
        guard let c = color.usingColorSpace(.sRGB) else { return KouenTheme.RGBColor(red: 255, green: 255, blue: 255) }
        func byte(_ v: CGFloat) -> UInt8 { UInt8((min(max(v, 0), 1) * 255).rounded()) }
        return KouenTheme.RGBColor(red: byte(c.redComponent), green: byte(c.greenComponent), blue: byte(c.blueComponent))
    }

    private static func blend(_ base: NSColor, toward: NSColor, fraction: CGFloat) -> NSColor {
        guard let baseRGB = base.usingColorSpace(.sRGB),
              let towardRGB = toward.usingColorSpace(.sRGB)
        else { return base }
        let f = min(max(fraction, 0), 1)
        return NSColor(
            srgbRed: baseRGB.redComponent * (1 - f) + towardRGB.redComponent * f,
            green: baseRGB.greenComponent * (1 - f) + towardRGB.greenComponent * f,
            blue: baseRGB.blueComponent * (1 - f) + towardRGB.blueComponent * f,
            alpha: 1
        )
    }

    private static func perceivedBrightness(of color: NSColor) -> CGFloat {
        guard let rgb = color.usingColorSpace(.sRGB) else { return 0 }
        return rgb.redComponent * 0.299 + rgb.greenComponent * 0.587 + rgb.blueComponent * 0.114
    }
}

@MainActor
enum KouenChrome {
    private(set) static var current: KouenChromePalette = .fallback
    /// Window background opacity (0…1). When < 1, chrome backgrounds gain alpha so
    /// the underlying NSVisualEffectView blur can show through.
    static var backgroundOpacity: CGFloat = 1
    /// Terminal backdrop blur (0…100) from settings; the renderer applies this on each
    /// terminal surface. Chrome uses this for optional vibrancy tuning only.
    static var backgroundBlur: Int = 0

    static func update(themeName: String) {
        update(themeName: themeName, opacity: backgroundOpacity, blur: backgroundBlur)
    }

    /// Resolve the palette honoring the user's `customBackgroundHex/customForegroundHex`
    /// overrides — when a terminal config explicitly sets `background = #000000`, we
    /// must paint pure black chrome rather than the named theme's tinted bg. Either
    /// override may be present alone; missing slots fall back to the theme so the
    /// chrome (sidebar/tabs/status line) tracks the same color as the terminal canvas.
    static func update(
        themeName: String,
        opacity: CGFloat,
        blur: Int = 0,
        backgroundHex: String? = nil,
        foregroundHex: String? = nil,
        cursorHex: String? = nil
    ) {
        // Resolve through the same single source of truth the terminal surface
        // uses, so chrome and terminal paint the identical canvas color.
        let canvas = ThemeManager.resolvedCanvas(
            themeName: themeName,
            customBackgroundHex: backgroundHex,
            customForegroundHex: foregroundHex,
            customCursorHex: cursorHex
        )
        current = KouenChromePalette.from(
            backgroundHex: canvas.backgroundHex,
            foregroundHex: canvas.foregroundHex,
            cursorHex: canvas.cursorHex,
            opacity: max(0, min(1, opacity))
        )
        backgroundOpacity = max(0, min(1, opacity))
        backgroundBlur = max(0, min(100, blur))
    }
}
