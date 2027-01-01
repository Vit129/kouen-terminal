import Foundation

/// A platform-independent 24-bit color with optional alpha. The theme layer stays free
/// of AppKit/CoreGraphics so it can be unit-tested without a GUI and reused by the
/// engine, the renderer, and the chrome. Conversion to `NSColor`/`CGColor` lives in the
/// app/kit layer.
///
/// JSON form is the conventional `#rrggbb` (or `#rrggbbaa`) hex string, so `.kouentheme`
/// files are human-readable and diff-friendly.
public struct RGBColor: Equatable, Sendable, Hashable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8
    /// 0–255; 255 = fully opaque. Most theme colors are opaque; alpha is preserved for
    /// completeness (e.g. selection tints).
    public var alpha: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8 = 255) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// Parse `#rgb`, `#rrggbb`, or `#rrggbbaa` (leading `#` optional, case-insensitive).
    /// Returns nil for malformed input.
    public init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.allSatisfy({ $0.isHexDigit }) else { return nil }
        switch s.count {
        case 3: // #rgb shorthand
            let chars = Array(s)
            guard
                let r = UInt8(String([chars[0], chars[0]]), radix: 16),
                let g = UInt8(String([chars[1], chars[1]]), radix: 16),
                let b = UInt8(String([chars[2], chars[2]]), radix: 16)
            else { return nil }
            self.init(red: r, green: g, blue: b)
        case 6:
            guard let value = UInt32(s, radix: 16) else { return nil }
            self.init(
                red: UInt8((value >> 16) & 0xFF),
                green: UInt8((value >> 8) & 0xFF),
                blue: UInt8(value & 0xFF)
            )
        case 8:
            guard let value = UInt32(s, radix: 16) else { return nil }
            self.init(
                red: UInt8((value >> 24) & 0xFF),
                green: UInt8((value >> 16) & 0xFF),
                blue: UInt8((value >> 8) & 0xFF),
                alpha: UInt8(value & 0xFF)
            )
        default:
            return nil
        }
    }

    /// Lowercase `#rrggbb`, or `#rrggbbaa` when not fully opaque.
    public var hexString: String {
        let base = String(format: "#%02x%02x%02x", red, green, blue)
        return alpha == 255 ? base : base + String(format: "%02x", alpha)
    }

    /// Perceived brightness (0–1) via the Rec. 601 luma weights — used to classify a
    /// theme as light or dark so chrome can pick legible foregrounds.
    public var perceivedBrightness: Double {
        (0.299 * Double(red) + 0.587 * Double(green) + 0.114 * Double(blue)) / 255.0
    }

    public var isDark: Bool { perceivedBrightness < 0.5 }

    /// Linearly mix toward `other` by `fraction` (0 = self, 1 = other), per channel.
    /// Alpha is mixed too. Used for effects like faint/dim (mixing fg toward bg).
    public func blended(toward other: RGBColor, fraction: Double) -> RGBColor {
        let f = min(max(fraction, 0), 1)
        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 {
            UInt8((Double(a) * (1 - f) + Double(b) * f).rounded())
        }
        return RGBColor(
            red: mix(red, other.red),
            green: mix(green, other.green),
            blue: mix(blue, other.blue),
            alpha: mix(alpha, other.alpha)
        )
    }
}

// MARK: - WCAG contrast

public extension RGBColor {
    /// WCAG relative luminance (0…1).
    var relativeLuminance: Double {
        func channel(_ v: UInt8) -> Double {
            let s = Double(v) / 255
            return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
    }

    /// WCAG contrast ratio between two colors (1…21). Symmetric.
    static func contrastRatio(_ a: RGBColor, _ b: RGBColor) -> Double {
        let la = a.relativeLuminance, lb = b.relativeLuminance
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Lift this color toward black or white (whichever raises contrast vs `background`) by the
    /// minimal amount needed to meet `ratio`. Returns self when it already passes, or the
    /// extreme as a best effort when even that can't reach the ratio (a mid-tone background).
    func ensuringContrast(against background: RGBColor, ratio: Double) -> RGBColor {
        guard Self.contrastRatio(self, background) < ratio else { return self }
        let target: RGBColor = background.relativeLuminance < 0.5
            ? RGBColor(red: 255, green: 255, blue: 255)
            : RGBColor(red: 0, green: 0, blue: 0)
        guard Self.contrastRatio(target, background) >= ratio else { return target }
        var lo = 0.0, hi = 1.0
        for _ in 0 ..< 12 { // binary search the minimal blend toward the target
            let mid = (lo + hi) / 2
            if Self.contrastRatio(blended(toward: target, fraction: mid), background) >= ratio { hi = mid }
            else { lo = mid }
        }
        return blended(toward: target, fraction: hi)
    }

    /// The opacity (at least `minimum`) at which this color, drawn over `background`, meets
    /// `ratio`. Returns 1 when even the opaque color can't.
    func opacity(over background: RGBColor, ratio: Double, minimum: Double) -> Double {
        for percent in Int((minimum * 100).rounded()) ..< 100 {
            let alpha = Double(percent) / 100
            if Self.contrastRatio(background.blended(toward: self, fraction: alpha), background) >= ratio { return alpha }
        }
        return 1
    }
}

extension RGBColor: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let hex = try container.decode(String.self)
        guard let parsed = RGBColor(hex: hex) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid color hex string: \(hex)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hexString)
    }
}
