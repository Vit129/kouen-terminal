import XCTest
@testable import KouenApp

final class SplitWorktreePickerLogicTests: XCTestCase {
    private let porcelain = """
    worktree /r/main
    HEAD aaa
    branch refs/heads/main

    worktree /r/main/.kouen-worktrees/fix-a
    HEAD bbb
    branch refs/heads/fix/a

    worktree /r/bare.git
    bare

    worktree /r/main/.kouen-worktrees/fix-b
    HEAD ccc
    detached

    """

    private func items() -> [SplitWorktreeItem] { SplitWorktreePickerLogic.items(fromPorcelain: porcelain) }

    func testPorcelainParsingSkipsBareAndNamesBranches() {
        let items = items()
        XCTAssertEqual(items.map(\.path), ["/r/main", "/r/main/.kouen-worktrees/fix-a", "/r/main/.kouen-worktrees/fix-b"])
        XCTAssertEqual(items[0].title, "main")
        XCTAssertEqual(items[1].title, "fix/a")
        XCTAssertEqual(items[2].title, "(detached) fix-b")
    }

    func testMoreThanNineWorktreesAreCapped() {
        let text = (0 ..< 12).map { "worktree /r/w\($0)\nHEAD h\nbranch refs/heads/b\($0)\n" }.joined(separator: "\n")
        XCTAssertEqual(SplitWorktreePickerLogic.items(fromPorcelain: text).count, 9)
    }

    func testSingleWorktreeOrNoneNeedsNoPicker() {
        XCTAssertFalse(SplitWorktreePickerLogic.needsPicker([]))
        XCTAssertFalse(SplitWorktreePickerLogic.needsPicker(Array(items().prefix(1))))
        XCTAssertTrue(SplitWorktreePickerLogic.needsPicker(items()))
    }

    func testPreselectPrefersLongestMatchingWorktreeOverParentCheckout() {
        let i = SplitWorktreePickerLogic.preselect(items: items(), currentFolder: "/r/main/.kouen-worktrees/fix-a/src", remembered: nil)
        XCTAssertEqual(i, 1)
        XCTAssertEqual(SplitWorktreePickerLogic.preselect(items: items(), currentFolder: "/r/main/Sources", remembered: nil), 0)
        // Sibling folder with a shared name prefix must not match.
        XCTAssertEqual(SplitWorktreePickerLogic.preselect(items: items(), currentFolder: "/r/main-other", remembered: nil), 0)
    }

    func testRememberedPickWinsWhileItStillExists() {
        let remembered = "/r/main/.kouen-worktrees/fix-b"
        XCTAssertEqual(SplitWorktreePickerLogic.preselect(items: items(), currentFolder: "/r/main", remembered: remembered), 2)
        // Removed worktree: fall back to the current folder.
        XCTAssertEqual(SplitWorktreePickerLogic.preselect(items: items(), currentFolder: "/r/main/.kouen-worktrees/fix-a", remembered: "/r/gone"), 1)
        XCTAssertEqual(SplitWorktreePickerLogic.preselect(items: items(), currentFolder: nil, remembered: "/r/gone"), 0)
    }

    func testDigitSelectionBounds() {
        XCTAssertNil(SplitWorktreePickerLogic.index(forDigit: 0, count: 3))
        XCTAssertEqual(SplitWorktreePickerLogic.index(forDigit: 1, count: 3), 0)
        XCTAssertEqual(SplitWorktreePickerLogic.index(forDigit: 3, count: 3), 2)
        XCTAssertNil(SplitWorktreePickerLogic.index(forDigit: 4, count: 3))
        XCTAssertNil(SplitWorktreePickerLogic.index(forDigit: 9, count: 0))
    }

    func testCacheFindsRepoByFolderAndIsColdOtherwise() {
        var cache = SplitWorktreeCache()
        XCTAssertNil(cache.items(containing: "/r/main"))
        cache.store(items())
        XCTAssertEqual(cache.items(containing: "/r/main/.kouen-worktrees/fix-b/x")?.count, 3)
        XCTAssertNil(cache.items(containing: "/elsewhere"))
    }

    func testTabMemoryIsPerTab() {
        var memory = SplitWorktreeTabMemory()
        let a = UUID(), b = UUID()
        memory.remember("/r/main", tab: a)
        XCTAssertEqual(memory.remembered(tab: a), "/r/main")
        XCTAssertNil(memory.remembered(tab: b))
    }
}
