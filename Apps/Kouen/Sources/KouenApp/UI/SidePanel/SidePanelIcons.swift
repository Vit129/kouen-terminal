import AppKit

/// Icons of the section headers. An arrow into the right column puts something away there: the
/// whole panel, or a pulled-out section. The system symbols with that meaning fill the column,
/// which reads as a split button at this size.
enum SidePanelIcons {
    static let restoreSymbol = "arrow.up.right.and.arrow.down.left"
    static let fullSizeSymbol = "arrow.down.left.and.arrow.up.right"

    /// Two equal halves: the section becomes as wide as the terminal.
    static let pullOutSymbol = "rectangle.split.2x1"

    static func intoPanel(_ label: String) -> NSImage {
        let image = NSImage(size: NSSize(width: 15, height: 12), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), xRadius: 2, yRadius: 2)
            path.move(to: NSPoint(x: 10.5, y: 0.75))
            path.line(to: NSPoint(x: 10.5, y: rect.maxY - 0.75))
            let tip = 8.25
            let barb = tip - 2
            path.move(to: NSPoint(x: 3, y: rect.midY))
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
