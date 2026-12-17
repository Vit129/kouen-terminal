import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class PaneFocusRoutingTests: XCTestCase {
    func testPreferredSurfaceIDRespectsActiveRightPaneInsteadOfFirstLeftPane() {
        let leftSurface = UUID()
        let rightSurface = UUID()
        let leftLeaf = PaneLeaf(id: UUID(), surfaceID: leftSurface, surfaces: [PaneSurface(id: leftSurface, title: "Claude")], activeSurfaceID: leftSurface)
        let rightLeaf = PaneLeaf(id: UUID(), surfaceID: rightSurface, surfaces: [PaneSurface(id: rightSurface, title: "Antigravity")], activeSurfaceID: rightSurface)
        let root: PaneNode = .branch(direction: .horizontal, ratio: 0.5, first: .leaf(leftLeaf), second: .leaf(rightLeaf))
        let tab = Tab(title: "Work", cwd: "/tmp", rootPane: root, activePaneID: rightLeaf.id)

        XCTAssertEqual(SplitPaneCoordinator.preferredSurfaceID(in: tab), rightSurface)
    }

    func testPreferredSurfaceIDFallsBackToFirstSurfaceWhenActivePaneMissing() {
        let leftSurface = UUID()
        let rightSurface = UUID()
        let leftLeaf = PaneLeaf(id: UUID(), surfaceID: leftSurface, surfaces: [PaneSurface(id: leftSurface, title: "Left")], activeSurfaceID: leftSurface)
        let rightLeaf = PaneLeaf(id: UUID(), surfaceID: rightSurface, surfaces: [PaneSurface(id: rightSurface, title: "Right")], activeSurfaceID: rightSurface)
        let root: PaneNode = .branch(direction: .horizontal, ratio: 0.5, first: .leaf(leftLeaf), second: .leaf(rightLeaf))
        let tab = Tab(title: "Work", cwd: "/tmp", rootPane: root, activePaneID: UUID())

        XCTAssertEqual(SplitPaneCoordinator.preferredSurfaceID(in: tab), leftSurface)
    }
}
