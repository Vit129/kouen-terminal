import XCTest
@testable import KouenApp

final class ReviewViewedFilesTests: XCTestCase {
    private func file(_ path: String, _ patch: String = "p", kind: ReviewDiff.Kind = .unstaged) -> ReviewDiff.File {
        ReviewDiff.File(path: path, kind: kind, patch: patch)
    }

    func testAFileThatChangesAgainIsNoLongerViewed() {
        var viewed = ReviewViewedFiles()
        viewed.set(true, for: file("a"))
        XCTAssertTrue(viewed.contains(file("a")))
        XCTAssertFalse(viewed.contains(file("a", "p2")))
        XCTAssertFalse(viewed.contains(file("a", kind: .staged)))
        XCTAssertEqual(viewed.count(in: [file("a"), file("b")]), 1)

        viewed.set(false, for: file("a"))
        XCTAssertEqual(viewed.count(in: [file("a"), file("b")]), 0)
    }

    func testNextSkipsViewedFilesAndStartsOverFromTheTop() {
        let files = [file("a"), file("b"), file("c")]
        var viewed = ReviewViewedFiles()
        viewed.set(true, for: files[1])
        XCTAssertEqual(viewed.next(after: files[0].id, in: files)?.path, "c")
        viewed.set(true, for: files[2])
        XCTAssertEqual(viewed.next(after: files[2].id, in: files)?.path, "a")
        viewed.set(true, for: files[0])
        XCTAssertNil(viewed.next(after: files[0].id, in: files))
        XCTAssertNil(viewed.next(after: "gone", in: []))
    }

    func testNameAndFolderSplitThePath() {
        XCTAssertEqual(file("skills/debug/SKILL.md").name, "SKILL.md")
        XCTAssertEqual(file("skills/debug/SKILL.md").folder, "skills/debug")
        XCTAssertEqual(file("README.md").folder, "")
    }
}
