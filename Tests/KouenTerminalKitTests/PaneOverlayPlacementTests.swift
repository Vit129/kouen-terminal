import XCTest
@testable import KouenTerminalKit

final class PaneOverlayPlacementTests: XCTestCase {
    /// The close button is in the second column from the right, at any font size, pane width and
    /// padding. The overlay must end to its left, but stay within a few columns of the corner.
    func testOverlayClearsCloseButtonAndStaysNearCorner() {
        for cellWidth in [12, 19, 30] {
            for padding in [0, 28] {
                for paneWidth in 1200 ..< 1200 + cellWidth {
                    let grid = LiveResizeGeometry.compute(
                        pixelWidth: paneWidth, pixelHeight: 800, basePadX: padding, basePadY: 0,
                        cellWidth: cellWidth, cellHeight: 38, balanced: true, frozenOrigin: nil
                    )
                    let closeButtonLeft = grid.originX + (grid.cols - 2) * cellWidth
                    let overlayRight = CGFloat(paneWidth) - PaneOverlayPlacement.trailingInset(
                        paddingX: CGFloat(padding), cellWidth: CGFloat(cellWidth)
                    )
                    XCTAssertLessThanOrEqual(overlayRight, CGFloat(closeButtonLeft))
                    XCTAssertGreaterThanOrEqual(overlayRight, CGFloat(paneWidth - padding - 4 * cellWidth))
                }
            }
        }
    }
}
