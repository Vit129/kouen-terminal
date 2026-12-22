import Foundation
import KouenGit
@testable import KouenApp
import XCTest

@MainActor
final class ReviewAutoShowTests: XCTestCase {
    private actor Worktree {
        var content = "before"
        var reads = 0
        func set(_ value: String) { content = value }
        func read() -> ReviewDiff.Fingerprint {
            reads += 1
            // No such folder: the watcher stays silent, so tests drive every check.
            return .init(root: "/nonexistent-review-auto-show", tracked: content, untracked: [])
        }
    }

    private let worktree = Worktree()
    private var shown: [String] = []

    private func makeController() -> ReviewAutoShowController {
        ReviewAutoShowController(fingerprint: { [worktree] _ in await worktree.read() },
                                 show: { [weak self] tab, _ in self?.shown.append(tab) })
    }

    private func update(_ controller: ReviewAutoShowController, _ working: Bool?, active: String = "a") async {
        let before = await worktree.reads
        controller.update(tabs: [.init(id: "a", cwd: "/r", isWorking: working), .init(id: "b", cwd: "/r", isWorking: false)],
                          activeTabID: active)
        // Let the baseline or check task started by the update finish.
        for _ in 0..<50 {
            if await worktree.reads > before { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        try? await Task.sleep(for: .milliseconds(10))
    }

    func testOpensOnceWhenTurnChangesFilesAndIgnoresEarlierChanges() async {
        let controller = makeController()
        await update(controller, true)
        await controller.check(tabID: "a")
        XCTAssertEqual(shown, [], "Changes from before the turn must not open the review")
        await worktree.set("edited")
        await controller.check(tabID: "a")
        await controller.check(tabID: "a")
        XCTAssertEqual(shown, ["a"])
    }

    func testClosingKeepsItClosedUntilNextTurnEvenAcrossAPermissionPrompt() async {
        let controller = makeController()
        await update(controller, true)
        await worktree.set("one")
        await controller.check(tabID: "a")
        controller.dismiss(tabID: "a")
        await update(controller, nil)
        await update(controller, true)
        await worktree.set("two")
        await controller.check(tabID: "a")
        await update(controller, false)
        XCTAssertEqual(shown, ["a"])

        await update(controller, true)
        await worktree.set("three")
        await controller.check(tabID: "a")
        XCTAssertEqual(shown, ["a", "a"])
    }

    func testBackgroundTurnOpensWhenItsTabIsSelected() async {
        let controller = makeController()
        await update(controller, true, active: "b")
        await worktree.set("edited")
        await update(controller, false, active: "b")
        XCTAssertEqual(shown, [])
        await update(controller, false, active: "a")
        XCTAssertEqual(shown, ["a"])
    }

    func testDoesNotOpenWhenTurnLeavesNoChanges() async {
        let controller = makeController()
        await update(controller, true)
        await worktree.set("")
        await controller.check(tabID: "a")
        XCTAssertEqual(shown, [])
    }

    func testFingerprintSeesRepeatedEditsAndNewFilesAndWatcherReportsThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: String...) {
            let result = GitRunner.shared.execute(arguments, in: root.path)
            XCTAssertTrue(result.isSuccess, result.stderr)
        }
        func write(_ text: String, to name: String) throws {
            try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        git("init")
        try write("base\n", to: "file")
        git("add", "file")
        git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "base")

        let clean = await ReviewDiff.fingerprint(cwd: root.path)
        XCTAssertEqual(clean?.isClean, true)
        try write("one\n", to: "file")
        let first = await ReviewDiff.fingerprint(cwd: root.path)
        try write("two\n", to: "file")
        let second = await ReviewDiff.fingerprint(cwd: root.path)
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first, second)
        try write("new\n", to: "added")
        let third = await ReviewDiff.fingerprint(cwd: root.path)
        XCTAssertNotEqual(second, third)

        let reported = expectation(description: "file change reported")
        let listener = Task {
            for await _ in WorktreeChanges.stream(root: root.path) {
                reported.fulfill()
                break
            }
        }
        try await Task.sleep(for: .milliseconds(500))
        try write("three\n", to: "file")
        await fulfillment(of: [reported], timeout: 10)
        listener.cancel()
    }

    func testCountsLinesAndFindsLatestChangedFile() {
        let a = ReviewDiff.File(path: "a", kind: .unstaged, patch: "@@ -1 +1,2 @@\n-x\n+y\n+z\n")
        let b = ReviewDiff.File(path: "b", kind: .unstaged, patch: "@@ -1 +1 @@\n-x\n+y\n")
        let edited = ReviewDiff.File(path: "b", kind: .unstaged, patch: "@@ -1 +1 @@\n-x\n+q\n")
        XCTAssertEqual([a.additions, a.deletions], [2, 1])
        XCTAssertEqual(ReviewDiff.firstChangedFile(from: [a, b], to: [a, edited])?.path, "b")
        XCTAssertNil(ReviewDiff.firstChangedFile(from: [a, b], to: [a, b]))
    }
}
