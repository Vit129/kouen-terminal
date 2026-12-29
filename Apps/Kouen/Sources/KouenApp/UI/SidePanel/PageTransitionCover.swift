import AppKit
import WebKit

/// A still of the page, laid over it while it changes size. A web page lays out in another
/// process, so without this the old layout shows stretched or cut for a few frames.
@MainActor
final class PageTransitionCover: NSView {
    /// A page that does not answer (still loading, or its window is hidden) is not waited for longer.
    private static let longestWait: TimeInterval = 0.4
    private var isLeaving = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// `filler` is the empty room below the page, which the new size may use.
    /// Calls `change` once the still is up, or at once when there is no still to show.
    static func run(over page: WKWebView, and filler: NSView, in container: NSView, change: @escaping () -> Void) {
        guard page.window != nil, let host = container.superview else {
            return change()
        }
        page.takeSnapshot(with: nil) { [weak page, weak filler, weak container] image, _ in
            guard let image, let page, let container, page.superview === container else {
                return change()
            }
            let rows = filler.map { $0.isHidden ? page.frame : page.frame.union($0.frame) } ?? page.frame
            let area = NSRect(x: 0, y: rows.minY, width: container.bounds.width, height: rows.height)
            let cover = PageTransitionCover(frame: host.convert(area, from: container))
            cover.wantsLayer = true
            cover.layer?.backgroundColor = KouenChrome.current.terminalBackground.cgColor
            let still = NSImageView(frame: NSRect(x: page.frame.minX, y: page.frame.minY - rows.minY, width: page.frame.width, height: page.frame.height))
            still.image = image
            still.imageScaling = .scaleAxesIndependently
            cover.addSubview(still)
            host.addSubview(cover, positioned: .above, relativeTo: container)
            change()
            container.layoutSubtreeIfNeeded()
            // Two frames: the first lays out for the new width, the second has it on screen.
            page.callAsyncJavaScript(
                "await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))",
                arguments: [:], in: nil, in: .defaultClient
            ) { _ in cover.leave() }
            DispatchQueue.main.asyncAfter(deadline: .now() + longestWait) { cover.leave() }
        }
    }

    private func leave() {
        guard !isLeaving else { return }
        isLeaving = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : KouenDesign.Motion.fast
            animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated { self.removeFromSuperview() }
        }
    }
}
