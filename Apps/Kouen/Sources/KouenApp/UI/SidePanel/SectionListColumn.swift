import CoreGraphics

/// Changes, Files and Browser list their items beside the content once the section is wide
/// enough, and above it when it is not.
enum SectionListColumn {
    static let minSectionWidth: CGFloat = 440
    static let maxWidth: CGFloat = 220

    /// Width of the list column, or nil when the section is too narrow for one.
    static func width(inSection width: CGFloat) -> CGFloat? {
        width >= minSectionWidth ? min(maxWidth, (width * 0.35).rounded()) : nil
    }
}
