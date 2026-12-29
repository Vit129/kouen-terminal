import XCTest
import KouenCore
@testable import KouenApp

@MainActor
final class DaemonSyncServiceOrderingTests: XCTestCase {
    private func snapshot(revision: Int) -> SessionSnapshot {
        var snap = SessionSnapshot()
        snap.revision = revision
        return snap
    }

    private func callSync(_ service: DaemonSyncService, metadataOnly: Bool = true) -> Bool {
        service.sync(metadataOnly: metadataOnly)
    }

    func testSyncOverloadSupersedesOlderInFlightAsyncFetchWithoutError() async {
        let service = DaemonSyncService(coordinator: SessionCoordinator.shared)
        var errorCount = 0
        service.ensureSubscriptionForTest = {}
        service.noteDaemonErrorForTest = { (_: Error) in errorCount += 1 }

        var releaseAsync: CheckedContinuation<SessionSnapshot, Error>?
        service.asyncFetchSnapshotForTest = {
            try await withCheckedThrowingContinuation { cont in
                releaseAsync = cont
            }
        }
        service.syncFetchSnapshotForTest = {
            self.snapshot(revision: 20)
        }

        // Start async fetch (seq 1) and wait until it suspends inside the fetch.
        let asyncTask = Task { @MainActor in
            await service.sync(metadataOnly: true)
        }
        while releaseAsync == nil {
            await Task.yield()
        }

        // Synchronous sync (seq 2) runs and applies revision 20 while async fetch (seq 1) is still in flight.
        let syncResult = callSync(service)
        XCTAssertTrue(syncResult)
        XCTAssertEqual(service.lastRevision, 20)

        // Older async fetch (seq 1) returns revision 10: must be dropped AND not reported as a daemon error.
        releaseAsync?.resume(returning: snapshot(revision: 10))
        let asyncResult = await asyncTask.value
        XCTAssertTrue(asyncResult, "dropping a stale response must not report failure to callers")
        XCTAssertEqual(service.lastRevision, 20, "stale async response must not overwrite newer sync snapshot")
        XCTAssertEqual(errorCount, 0, "dropping a stale response must not call noteDaemonError")
    }

    func testStaleAsyncErrorDoesNotTriggerDaemonError() async {
        let service = DaemonSyncService(coordinator: SessionCoordinator.shared)
        var errorCount = 0
        service.ensureSubscriptionForTest = {}
        service.noteDaemonErrorForTest = { (_: Error) in errorCount += 1 }

        var releaseAsync: CheckedContinuation<SessionSnapshot, Error>?
        service.asyncFetchSnapshotForTest = {
            try await withCheckedThrowingContinuation { cont in
                releaseAsync = cont
            }
        }
        service.syncFetchSnapshotForTest = {
            self.snapshot(revision: 30)
        }

        let asyncTask = Task { @MainActor in
            await service.sync(metadataOnly: true)
        }
        while releaseAsync == nil {
            await Task.yield()
        }

        let syncResult = callSync(service)
        XCTAssertTrue(syncResult)
        XCTAssertEqual(service.lastRevision, 30)

        releaseAsync?.resume(throwing: DaemonClientError.timeout)
        let asyncResult = await asyncTask.value
        XCTAssertFalse(asyncResult)
        XCTAssertEqual(errorCount, 0, "stale fetch error after a newer snapshot applied must not trigger daemon error UI")
    }

    func testNewerAsyncFetchAfterSyncAppliesNormally() async {
        let service = DaemonSyncService(coordinator: SessionCoordinator.shared)
        service.ensureSubscriptionForTest = {}
        service.syncFetchSnapshotForTest = { self.snapshot(revision: 5) }
        service.asyncFetchSnapshotForTest = { self.snapshot(revision: 6) }

        let firstResult = callSync(service)
        XCTAssertTrue(firstResult)
        XCTAssertEqual(service.lastRevision, 5)
        let secondResult = await service.sync(metadataOnly: true)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(service.lastRevision, 6)
    }
}
