import AppKit
import SwiftUI
import XCTest
@testable import KouenApp

/// The sidebar's buttons are centred in a row of `tabBarHeight`; the title beside them must be too.
@MainActor
final class TopRowHeightTests: XCTestCase {
    func testTitleRowIsAsHighAsTheSidebarsRowUnderATransparentTitlebar() {
        for sessionFirst in [true, false] {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            defer { window.close() }
            let content = NSView()
            window.contentView = content
            let bar = TerminalTabBarView(sessionFirst: sessionFirst)
            bar.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.topAnchor.constraint(equalTo: content.topAnchor),
                bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            ])
            content.layoutSubtreeIfNeeded()
            XCTAssertEqual(bar.frame.height, KouenDesign.tabBarHeight, "session-first: \(sessionFirst)")
            guard sessionFirst else { continue }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let drawn = drawnRows(of: bar)
            XCTAssertEqual(drawn.max(), KouenDesign.tabBarHeight - 1, "the line under the row is not at its bottom")
            // What is left without that line is the need-you count, the tallest item.
            let items = drawn.filter { $0 < KouenDesign.tabBarHeight - 2 }
            let middle = ((items.min() ?? 0) + (items.max() ?? 0) + 1) / 2
            XCTAssertEqual(middle, KouenDesign.tabBarHeight / 2, accuracy: 1, "rows \(items)")
        }
    }

    func testSearchNoteWrapsInTheFileList() {
        func height(_ text: String) -> CGFloat {
            let host = NSHostingView(rootView: List { FileTreeSearchNote(text: text) }.listStyle(.sidebar))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            return tables(in: host).first.map { $0.numberOfRows > 0 ? $0.rect(ofRow: 0).height : 0 } ?? 0
        }
        let short = height("Searching…")
        XCTAssertGreaterThan(short, 0)
        let long = FileTreeTextSearch.note(query: "login", root: "/Users/me", hasFiles: false, matches: [], home: "/Users/me")
        XCTAssertGreaterThan(height(long ?? ""), short + 12, "the note is cut to one line")
    }

    private func tables(in view: NSView) -> [NSTableView] {
        (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables)
    }

    /// Points from the top that hold anything other than the row's background.
    private func drawnRows(of view: NSView) -> [CGFloat] {
        guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return [] }
        view.cacheDisplay(in: view.bounds, to: image)
        if let path = ProcessInfo.processInfo.environment["TOP_ROW_PNG"] {
            try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        let scale = CGFloat(image.pixelsHigh) / view.bounds.height
        let background = image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 4)
        let rows = (0..<image.pixelsHigh).filter { y in
            (0..<image.pixelsWide).contains { x in
                guard let a = image.colorAt(x: x, y: y), let b = background else { return false }
                return abs(a.alphaComponent - b.alphaComponent) + abs(a.whiteness - b.whiteness) > 0.04
            }
        }
        return Set(rows.map { (CGFloat($0) / scale).rounded(.down) }).sorted()
    }
}

private extension NSColor {
    var whiteness: CGFloat {
        let c = usingColorSpace(.deviceRGB) ?? .black
        return (c.redComponent + c.greenComponent + c.blueComponent) / 3 * c.alphaComponent
    }
}
