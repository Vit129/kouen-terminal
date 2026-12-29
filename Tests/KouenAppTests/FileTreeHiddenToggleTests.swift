import XCTest
import KouenCore
@testable import KouenApp

@MainActor
final class FileTreeHiddenToggleTests: XCTestCase {
    private func makeTempTree() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-hidden-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("openSub/.config"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("collapsedSub"), withIntermediateDirectories: true)
        try Data("v".utf8).write(to: root.appendingPathComponent("openSub/visible.txt"))
        try Data("h".utf8).write(to: root.appendingPathComponent("openSub/.env"))
        try Data("c".utf8).write(to: root.appendingPathComponent("collapsedSub/keep.txt"))
        try Data("s".utf8).write(to: root.appendingPathComponent("collapsedSub/.secret"))
        return root
    }

    func testTogglingHiddenOptionsRefreshesExpandedAndPreviouslyLoadedCollapsedFolders() async throws {
        let root = try makeTempTree()
        defer { try? FileManager.default.removeItem(at: root) }

        let watcher = FileTreeWatcher()
        let hiddenOff = FileTreeScanOptions(showsHiddenFiles: false, showsHiddenFolders: false)
        let hiddenOn = FileTreeScanOptions(showsHiddenFiles: true, showsHiddenFolders: true)

        let rootNodes = try await watcher.scan(rootPath: root.path, options: hiddenOff).map(FileTreeNode.init(node:))
        let openSub = try XCTUnwrap(rootNodes.first { $0.node.name == "openSub" })
        let collapsedSub = try XCTUnwrap(rootNodes.first { $0.node.name == "collapsedSub" })

        openSub.children = try await watcher.expand(node: openSub.node, gitStatus: [:], options: hiddenOff).map(FileTreeNode.init(node:))
        openSub.isExpanded = true
        let originalVisibleChild = try XCTUnwrap(openSub.children?.first { $0.node.name == "visible.txt" })

        collapsedSub.children = try await watcher.expand(node: collapsedSub.node, gitStatus: [:], options: hiddenOff).map(FileTreeNode.init(node:))
        collapsedSub.isExpanded = false
        let originalKeepChild = try XCTUnwrap(collapsedSub.children?.first { $0.node.name == "keep.txt" })

        XCTAssertEqual(openSub.children?.map(\.node.name), ["visible.txt"])
        XCTAssertEqual(collapsedSub.children?.map(\.node.name), ["keep.txt"])

        _ = await FileTreeNode.reconcileLoadedSubtrees(
            in: rootNodes,
            expand: { node, status, opts in try await watcher.expand(node: node, gitStatus: status, options: opts) },
            gitStatus: [:],
            options: hiddenOn
        )

        XCTAssertTrue(openSub.children?.contains { $0.node.name == ".env" } == true)
        XCTAssertTrue(openSub.children?.contains { $0.node.name == ".config" } == true)
        XCTAssertTrue(openSub.children?.first { $0.node.name == "visible.txt" } === originalVisibleChild,
                      "Existing node identity must be preserved")
        XCTAssertTrue(collapsedSub.children?.contains { $0.node.name == ".secret" } == true)
        XCTAssertTrue(collapsedSub.children?.first { $0.node.name == "keep.txt" } === originalKeepChild,
                      "Existing node identity must be preserved")
        XCTAssertFalse(collapsedSub.isExpanded, "Collapsed folder must remain collapsed")

        // Turning hidden options back off must remove hidden nodes and return them for RL-040 retention.
        let retired = await FileTreeNode.reconcileLoadedSubtrees(
            in: rootNodes,
            expand: { node, status, opts in try await watcher.expand(node: node, gitStatus: status, options: opts) },
            gitStatus: [:],
            options: hiddenOff
        )
        XCTAssertFalse(openSub.children?.contains { $0.node.name == ".env" } == true)
        XCTAssertFalse(collapsedSub.children?.contains { $0.node.name == ".secret" } == true)
        XCTAssertTrue(retired.contains { $0.node.name == ".env" })
        XCTAssertTrue(retired.contains { $0.node.name == ".secret" })
    }
}
