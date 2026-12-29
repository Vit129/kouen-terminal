import AppKit

/// Icons for moving a section between the side panel and the terminal area. The system symbols
/// with the same meaning fill the column, which reads as a split button at this size.
enum SidePanelIcons {
    static let restoreSymbol = "arrow.up.right.and.arrow.down.left"
    static let fullSizeSymbol = "arrow.down.left.and.arrow.up.right"

    static func putBack(_ label: String) -> NSImage { panel(arrowPointsRight: true, label: label) }
    static func pullOut(_ label: String) -> NSImage { panel(arrowPointsRight: false, label: label) }

    /// A panel with its right column outlined and an arrow into or out of it.
    private static func panel(arrowPointsRight: Bool, label: String) -> NSImage {
        let image = NSImage(size: NSSize(width: 15, height: 12), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), xRadius: 2, yRadius: 2)
            path.move(to: NSPoint(x: 10.5, y: 0.75))
            path.line(to: NSPoint(x: 10.5, y: rect.maxY - 0.75))
            let tip = arrowPointsRight ? 8.25 : 3.0
            let tail = arrowPointsRight ? 3.0 : 8.25
            let barb = arrowPointsRight ? tip - 2 : tip + 2
            path.move(to: NSPoint(x: tail, y: rect.midY))
            path.line(to: NSPoint(x: tip, y: rect.midY))
            path.move(to: NSPoint(x: barb, y: rect.midY + 2))
            path.line(to: NSPoint(x: tip, y: rect.midY))
            path.line(to: NSPoint(x: barb, y: rect.midY - 2))
            path.lineWidth = 1.2
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = label
        return image
    }
}
