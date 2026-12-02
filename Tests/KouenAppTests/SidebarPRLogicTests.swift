import XCTest
@testable import KouenCore
@testable import KouenApp

final class SidebarPRLogicTests: XCTestCase {
    private func makePR(
        state: GitHubCLIClient.PRState = .open,
        isDraft: Bool = false,
        checksStatus: GitHubCLIClient.ChecksStatus = .pass,
        mergeable: Bool = true,
        reviewDecision: String? = nil
    ) -> GitHubCLIClient.PRInfo {
        GitHubCLIClient.PRInfo(
            number: 188,
            title: "Fix picker",
            state: state,
            url: "https://github.com/Vit129/kouen-terminal/pull/188",
            headRefName: "fix/picker",
            baseRefName: "main",
            isDraft: isDraft,
            checksStatus: checksStatus,
            mergeable: mergeable,
            reviewDecision: reviewDecision
        )
    }

    func testShouldFetchPRSkipsProtectedAndEmptyBranches() {
        XCTAssertFalse(SidebarPRLogic.shouldFetchPR(branch: ""))
        XCTAssertFalse(SidebarPRLogic.shouldFetchPR(branch: "main"))
        XCTAssertFalse(SidebarPRLogic.shouldFetchPR(branch: "master"))
        XCTAssertTrue(SidebarPRLogic.shouldFetchPR(branch: "feat/sidebar-pr-badge"))
    }

    func testMergeEligibilityGatesAndApprovedChecksWaiver() {
        XCTAssertEqual(
            SidebarPRLogic.evaluateMerge(makePR()),
            .init(canMerge: true, requiresChecksWaiver: false, disabledReason: nil)
        )
        XCTAssertEqual(
            SidebarPRLogic.evaluateMerge(makePR(checksStatus: .none)),
            .init(canMerge: true, requiresChecksWaiver: false, disabledReason: nil)
        )
        XCTAssertFalse(SidebarPRLogic.evaluateMerge(makePR(isDraft: true)).canMerge)
        XCTAssertFalse(SidebarPRLogic.evaluateMerge(makePR(mergeable: false)).canMerge)
        XCTAssertFalse(SidebarPRLogic.evaluateMerge(makePR(state: .merged)).canMerge)

        XCTAssertFalse(SidebarPRLogic.evaluateMerge(makePR(checksStatus: .fail, reviewDecision: nil)).canMerge)
        XCTAssertEqual(
            SidebarPRLogic.evaluateMerge(makePR(checksStatus: .fail, reviewDecision: "APPROVED")),
            .init(canMerge: true, requiresChecksWaiver: true, disabledReason: nil)
        )
        XCTAssertEqual(
            SidebarPRLogic.evaluateMerge(makePR(checksStatus: .pending, reviewDecision: "APPROVED")),
            .init(canMerge: true, requiresChecksWaiver: true, disabledReason: nil)
        )
    }
}
