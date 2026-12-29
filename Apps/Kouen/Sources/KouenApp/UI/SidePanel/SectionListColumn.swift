import CoreGraphics

/// Changes, Files and Browser list their items beside the content once the section is wide
/// enough, and above it when it is not.
enum SectionListColumn {
    static let minSectionWidth: CGFloat = 440
    static let maxWidth: CGFloat = 220
    static let minWidth: CGFloat = 120
    /// A dragged list leaves the page at least as wide as a phone.
    static let minContentWidth: CGFloat = 320

    /// Width of the list column, or nil when the section is too narrow for one. `dragged` is the
    /// width the user gave the list; the default otherwise.
    static func width(inSection width: CGFloat, dragged: CGFloat? = nil) -> CGFloat? {
        guard width >= minSectionWidth else { return nil }
        guard let dragged else { return min(maxWidth, (width * 0.35).rounded()) }
        return min(max(dragged, minWidth), width - minContentWidth)
    }
}
