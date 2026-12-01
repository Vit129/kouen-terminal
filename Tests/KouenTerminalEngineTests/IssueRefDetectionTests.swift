import XCTest
@testable import KouenTerminalEngine

final class IssueRefDetectionTests: XCTestCase {
    func testFindsPRRefs() {
        let m = URLDetection.allIssueRefs(in: "merge PR #207 (fix) and #8.")
        XCTAssertEqual(m.map(\.url), ["kouen-issue:207", "kouen-issue:8"])
        XCTAssertEqual(m.first?.columns, 9 ..< 13)
    }

    func testIgnoresNonRefs() {
        XCTAssertTrue(URLDetection.allIssueRefs(in: "### title a#1 x/#2 #abc #12ab ##3 &#39;").isEmpty)
    }

    func testWebURL() {
        XCTAssertEqual(URLDetection.issueWebURL(remote: "git@github.com:Vit129/skills.git\n", number: "207")?.absoluteString,
                       "https://github.com/Vit129/skills/issues/207")
        XCTAssertEqual(URLDetection.issueWebURL(remote: "https://github.com/a/b", number: "1")?.absoluteString,
                       "https://github.com/a/b/issues/1")
        XCTAssertNil(URLDetection.issueWebURL(remote: "git@gitlab.com:a/b.git", number: "1"))
    }
}
