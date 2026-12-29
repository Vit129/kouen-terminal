import AppKit
import XCTest
import KouenCore
@testable import KouenApp

@MainActor
final class FileTreeKeyboardVisiblePathsTests: XCTestCase {
    private func collectVisiblePaths(_ roots: [FileTreeNode]) -> [String] {
        var paths: [String] = []
        func collect(_ nodes: [FileTreeNode]) {
            for n in nodes {
                paths.append(n.node.path)
                if n.isExpanded, let children = n.children {
                    collect(children)
                }
            }
        }
        collect(roots)
        return paths
    }

    private func keyEvent(_ chars: String) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: chars,
            charactersIgnoringModifiers: chars,
            isARepeat: false,
            keyCode: 0
        )!
    }

    func testExpandCollapseAndChildLoadUpdateVisiblePathsForJKNavigation() {
        let sourcesFile = FileNode(id: "/r/Sources/main.swift", name: "main.swift", path: "/r/Sources/main.swift", isDirectory: false)
        let extraFile = FileNode(id: "/r/Sources/extra.swift", name: "extra.swift", path: "/r/Sources/extra.swift", isDirectory: false)
        let sources = FileTreeNode(node: FileNode(id: "/r/Sources", name: "Sources", path: "/r/Sources", isDirectory: true))
        let tests = FileTreeNode(node: FileNode(id: "/r/Tests", name: "Tests", path: "/r/Tests", isDirectory: true))
        let roots = [sources, tests]

        let nav = FileTreeKeyboardNavigator()
        let syncPaths: () -> Void = {
            nav.state.visiblePaths = self.collectVisiblePaths(roots)
        }
        syncPaths()
        nav.state.focusedPath = "/r/Sources"

        // Expand Sources and asynchronously load its child.
        sources.isExpanded = true
        FileTreeNode.handleExpansionChange(
            expanded: true,
            onTreeStructureChange: syncPaths,
            loadChildren: {
                FileTreeNode.applyLoadedChildren(to: sources, childNodes: [sourcesFile], onTreeStructureChange: syncPaths)
            }
        )
        let originalMain = sources.children?.first
        XCTAssertEqual(nav.state.visiblePaths, ["/r/Sources", "/r/Sources/main.swift", "/r/Tests"])
        XCTAssertTrue(nav.handle(keyEvent("j")))
        XCTAssertEqual(nav.state.focusedPath, "/r/Sources/main.swift")

        // Reconcile adds extra.swift while preserving main.swift node identity.
        FileTreeNode.applyReconciledChildren(to: sources, fresh: [sourcesFile, extraFile], onTreeStructureChange: syncPaths)
        XCTAssertTrue(sources.children?.first === originalMain)
        XCTAssertEqual(nav.state.visiblePaths, ["/r/Sources", "/r/Sources/main.swift", "/r/Sources/extra.swift", "/r/Tests"])

        // Collapse Sources — children must disappear from visiblePaths so j jumps straight to Tests.
        sources.isExpanded = false
        FileTreeNode.handleExpansionChange(
            expanded: false,
            onTreeStructureChange: syncPaths,
            loadChildren: {}
        )
        XCTAssertEqual(nav.state.visiblePaths, ["/r/Sources", "/r/Tests"])
        nav.state.focusedPath = "/r/Sources"
        XCTAssertTrue(nav.handle(keyEvent("j")))
        XCTAssertEqual(nav.state.focusedPath, "/r/Tests")
    }
}
