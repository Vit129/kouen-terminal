import AppKit

/// The edge between a section's list and its content. Dragging it reports the wanted list width;
/// a double click asks for the default (nil).
@MainActor
final class SectionListDivider: NSView {
    static let thickness: CGFloat = 6
    private let onResize: (CGFloat?) -> Void
    private var grabOffset: CGFloat = 0

    init(onResize: @escaping (CGFloat?) -> Void) {
        self.onResize = onResize
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("divider_tabList_browser")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

    override func mouseDown(with event: NSEvent) {
        grabOffset = convert(event.locationInWindow, from: nil).x - bounds.midX
        if event.clickCount == 2 { onResize(nil) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let superview else { return }
        onResize(superview.convert(event.locationInWindow, from: nil).x - grabOffset)
    }
}
