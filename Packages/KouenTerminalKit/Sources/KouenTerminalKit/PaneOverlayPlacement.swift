import CoreGraphics

/// Where a pane overlay sits so it leaves a terminal app's own top-right close button clickable.
public enum PaneOverlayPlacement {
    /// Claude Code draws its panel's close button in the second column from the right. Centering
    /// the grid can add up to one more column, and one stays empty so the two buttons do not touch.
    static let reservedColumns: CGFloat = 4
    public static let defaultTrailingInset: CGFloat = 8

    static func trailingInset(paddingX: CGFloat, cellWidth: CGFloat) -> CGFloat {
        paddingX + reservedColumns * cellWidth
    }
}

extension KouenTerminalSurfaceView {
    /// Distance in points between the pane's right edge and an overlay in its top-right corner.
    public var overlayTrailingInset: CGFloat {
        guard let cell = cellSizePoints() else { return PaneOverlayPlacement.defaultTrailingInset }
        return PaneOverlayPlacement.trailingInset(paddingX: paddingPointsX, cellWidth: cell.w)
    }
}
