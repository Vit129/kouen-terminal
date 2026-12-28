import XCTest
import KouenGit
@testable import KouenApp

@MainActor
final class BranchSwitchHelperTests: XCTestCase {
    func testCheckoutUsesLongerTimeoutThanDefaultAndReportsFailure() async {
        XCTAssertGreaterThan(BranchSwitchHelper.checkoutTimeout, GitRunner.defaultTimeout)

        let capturedTimeout = expectation(description: "checkout timeout passed")
        let failureShown = expectation(description: "failure message shown")
        final class TimeoutBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: TimeInterval?
            func set(_ v: TimeInterval?) { lock.lock(); value = v; lock.unlock() }
            func get() -> TimeInterval? { lock.lock(); defer { lock.unlock() }; return value }
        }
        let receivedTimeout = TimeoutBox()
        var messages: [String] = []
        var synced = false

        BranchSwitchHelper.shared.switchBranch(
            rootPath: "/tmp/repo",
            branch: "feature/missing",
            execute: { args, dir, timeout in
                XCTAssertEqual(args, ["checkout", "feature/missing"])
                XCTAssertEqual(dir, "/tmp/repo")
                receivedTimeout.set(timeout)
                capturedTimeout.fulfill()
                return GitResult(exitCode: 1, stdout: "", stderr: "error: pathspec 'feature/missing' did not match\n")
            },
            notify: { msg in
                messages.append(msg)
                failureShown.fulfill()
            },
            onSuccess: {
                synced = true
            }
        )

        await fulfillment(of: [capturedTimeout, failureShown], timeout: 3.0)
        XCTAssertEqual(receivedTimeout.get(), BranchSwitchHelper.checkoutTimeout)
        XCTAssertFalse(synced)
        XCTAssertTrue(messages.first?.contains("Failed to switch to feature/missing") == true, "got: \(messages)")
        XCTAssertTrue(messages.first?.contains("did not match") == true, "got: \(messages)")
    }

    func testCheckoutSuccessNotifiesAndSyncs() async {
        let done = expectation(description: "success handled")
        var messages: [String] = []
        var synced = false

        BranchSwitchHelper.shared.switchBranch(
            rootPath: "/tmp/repo",
            branch: "main",
            execute: { _, _, _ in GitResult(exitCode: 0, stdout: "", stderr: "") },
            notify: { messages.append($0) },
            onSuccess: {
                synced = true
                done.fulfill()
            }
        )

        await fulfillment(of: [done], timeout: 3.0)
        XCTAssertTrue(synced)
        XCTAssertEqual(messages, ["Switched to main"])
    }
}
