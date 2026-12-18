import Foundation
import XCTest
@testable import KouenSleepHelperCore
import KouenIPC

private final class LedgerFixture: @unchecked Sendable {
    private let lock = NSLock()
    var monotonicNow: TimeInterval = 1_000
    var alivePIDs: Set<Int32> = [1001, 1002]
    var startTokens: [Int32: HelperStartToken] = [
        1001: HelperStartToken(sec: 100, usec: 1),
        1002: HelperStartToken(sec: 200, usec: 2)
    ]
    var kernelSleepDisabled: Bool? = false
    var pmsetCalls: [Bool] = []
    var pmsetSucceeds = true
    var thermalCritical = false

    func makeLedger() -> SleepLeaseLedger {
        SleepLeaseLedger(
            monotonicNow: { self.withLock { $0.monotonicNow } },
            processProbe: HelperProcessProbe(
                isPIDAlive: { pid in self.withLock { $0.alivePIDs.contains(pid) } },
                startToken: { pid in self.withLock { $0.startTokens[pid] } }
            ),
            kernelSleepDisabled: { self.withLock { $0.kernelSleepDisabled } },
            setPmsetSleepDisabled: { desired in
                self.withLock {
                    $0.pmsetCalls.append(desired)
                    if $0.pmsetSucceeds {
                        $0.kernelSleepDisabled = desired
                    }
                    return $0.pmsetSucceeds
                }
            },
            isThermalCritical: { self.withLock { $0.thermalCritical } }
        )
    }

    func withLock<T>(_ body: (LedgerFixture) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }
}

final class SleepLeaseLedgerTests: XCTestCase {
    func test_TS_2501_BE_BL_multiOwnerLeaseIsolation() {
        let fixture = LedgerFixture()
        let ledger = fixture.makeLedger()

        let r1 = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "ownerA", leaseID: "work", reason: "Agent A"), peerPID: 1001)
        XCTAssertTrue(r1.ok)
        XCTAssertTrue(r1.desiredSleepDisabled)
        XCTAssertEqual(fixture.withLock { $0.pmsetCalls }, [true])

        let r2 = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "ownerB", leaseID: "manual", reason: "Manual B"), peerPID: 1002)
        XCTAssertTrue(r2.ok)
        XCTAssertEqual(r2.activeLeases.count, 2)

        // Owner B releases -> Owner A still holds disablesleep=1
        let r3 = ledger.handle(SleepLeaseRequest(action: .releaseAllForOwner, ownerKey: "ownerB"), peerPID: 1002)
        XCTAssertTrue(r3.ok)
        XCTAssertTrue(r3.desiredSleepDisabled)
        XCTAssertEqual(fixture.withLock { $0.kernelSleepDisabled }, true)

        // Owner A releases -> disablesleep=0
        let r4 = ledger.handle(SleepLeaseRequest(action: .releaseAllForOwner, ownerKey: "ownerA"), peerPID: 1001)
        XCTAssertTrue(r4.ok)
        XCTAssertFalse(r4.desiredSleepDisabled)
        XCTAssertEqual(fixture.withLock { $0.pmsetCalls }, [true, false])
    }

    func test_TS_2502_BE_BL_deadPIDCrashRecovery() {
        let fixture = LedgerFixture()
        let ledger = fixture.makeLedger()

        _ = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon", leaseID: "work"), peerPID: 1001)
        XCTAssertEqual(fixture.withLock { $0.kernelSleepDisabled }, true)

        fixture.withLock { $0.alivePIDs.remove(1001) }
        let tick = ledger.tickWatchdog()
        XCTAssertFalse(tick.desiredSleepDisabled)
        XCTAssertTrue(tick.activeLeases.isEmpty)
        XCTAssertEqual(fixture.withLock { $0.kernelSleepDisabled }, false)
    }

    func test_TS_2503_BE_BL_pidReuseEvictionViaStartToken() {
        let fixture = LedgerFixture()
        let ledger = fixture.makeLedger()

        _ = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon", leaseID: "work"), peerPID: 1001)
        XCTAssertEqual(fixture.withLock { $0.kernelSleepDisabled }, true)

        // PID 1001 still alive, but kernel recycled it to a new process with a new startToken
        fixture.withLock { $0.startTokens[1001] = HelperStartToken(sec: 999, usec: 5) }
        let tick = ledger.tickWatchdog()
        XCTAssertFalse(tick.desiredSleepDisabled)
        XCTAssertTrue(tick.activeLeases.isEmpty)
        XCTAssertEqual(fixture.withLock { $0.kernelSleepDisabled }, false)
    }

    func test_TS_2504_BE_BL_ttlClampAndMonotonicExpiry() {
        let fixture = LedgerFixture()
        let ledger = fixture.makeLedger()

        XCTAssertEqual(SleepLeaseLedger.clampTTL(nil), 60)
        XCTAssertEqual(SleepLeaseLedger.clampTTL(0), 15)
        XCTAssertEqual(SleepLeaseLedger.clampTTL(1), 15)
        XCTAssertEqual(SleepLeaseLedger.clampTTL(14), 15)
        XCTAssertEqual(SleepLeaseLedger.clampTTL(15), 15)
        XCTAssertEqual(SleepLeaseLedger.clampTTL(90), 90)
        XCTAssertEqual(SleepLeaseLedger.clampTTL(9999), 90)

        _ = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon", leaseID: "short", ttlSeconds: 1), peerPID: 1001)
        fixture.withLock { $0.monotonicNow = 1_014.9 }
        XCTAssertTrue(ledger.tickWatchdog().desiredSleepDisabled)

        fixture.withLock { $0.monotonicNow = 1_015.0 }
        let expired = ledger.tickWatchdog()
        XCTAssertFalse(expired.desiredSleepDisabled)
        XCTAssertTrue(expired.activeLeases.isEmpty)

        // Clamped max 90s even when 9999 requested
        _ = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon", leaseID: "long", ttlSeconds: 9999), peerPID: 1001)
        fixture.withLock { $0.monotonicNow = 1_015.0 + 89.0 }
        XCTAssertTrue(ledger.tickWatchdog().desiredSleepDisabled)
        fixture.withLock { $0.monotonicNow = 1_015.0 + 90.0 }
        XCTAssertFalse(ledger.tickWatchdog().desiredSleepDisabled)
    }

    func test_TS_2505_BE_BL_bidirectionalKernelDriftReconciliation() {
        let fixture = LedgerFixture()
        fixture.withLock { $0.kernelSleepDisabled = true }
        let ledger = fixture.makeLedger()

        // Empty ledger + kernel SleepDisabled=true -> reconciles to false
        let res1 = ledger.tickWatchdog()
        XCTAssertFalse(res1.desiredSleepDisabled)
        XCTAssertEqual(fixture.withLock { $0.pmsetCalls }, [false])

        // Acquire -> sets true
        _ = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon", leaseID: "work"), peerPID: 1001)
        XCTAssertEqual(fixture.withLock { $0.pmsetCalls }, [false, true])

        // Matching state calls pmset zero extra times
        _ = ledger.tickWatchdog()
        XCTAssertEqual(fixture.withLock { $0.pmsetCalls }, [false, true])

        // External tool forces SleepDisabled=false while lease active -> reconciles back to true
        fixture.withLock { $0.kernelSleepDisabled = false }
        let res2 = ledger.tickWatchdog()
        XCTAssertTrue(res2.desiredSleepDisabled)
        XCTAssertEqual(fixture.withLock { $0.pmsetCalls }, [false, true, true])
    }

    func test_TS_2506_BE_BL_thermalCriticalHardStop() {
        let fixture = LedgerFixture()
        let ledger = fixture.makeLedger()

        _ = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon", leaseID: "work"), peerPID: 1001)
        XCTAssertEqual(fixture.withLock { $0.kernelSleepDisabled }, true)

        fixture.withLock { $0.thermalCritical = true }
        let stopped = ledger.tickWatchdog()
        XCTAssertTrue(stopped.thermalCritical)
        XCTAssertFalse(stopped.desiredSleepDisabled)
        XCTAssertEqual(fixture.withLock { $0.kernelSleepDisabled }, false)
    }

    func test_TS_2522_BE_BL_preventPIDSpoofingBindsToPeerPID() {
        let fixture = LedgerFixture()
        let ledger = fixture.makeLedger()

        // peerPID <= 1 (kernel / launchd) must be rejected
        let rejected0 = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "evil", leaseID: "x"), peerPID: 0)
        XCTAssertFalse(rejected0.ok)
        let rejected1 = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "evil", leaseID: "x"), peerPID: 1)
        XCTAssertFalse(rejected1.ok)
        XCTAssertTrue(fixture.withLock { $0.pmsetCalls }.isEmpty)
    }

    func test_TS_2523_BE_BL_frameSizeSchemaReasonClampAndLeaseCaps() throws {
        // Oversized frame > 65_536 rejected
        let hugeReason = String(repeating: "a", count: 70_000)
        let hugeReq = SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon", leaseID: "1", reason: hugeReason)
        XCTAssertThrowsError(try SleepHelperFrameCodec.encode(hugeReq))

        // Unknown action rejected cleanly on decode
        let badJSON = Data("{\"action\":\"shellExec\",\"ownerKey\":\"x\"}".utf8)
        var len = UInt32(badJSON.count).bigEndian
        var frame = Data(bytes: &len, count: 4)
        frame.append(badJSON)
        XCTAssertThrowsError(try SleepHelperFrameCodec.decode(SleepLeaseRequest.self, from: &frame))

        // Reason control chars stripped + clamped <= 256, and per-owner cap = 16
        let fixture = LedgerFixture()
        let ledger = fixture.makeLedger()
        let dirtyReason = "Line1\n\r\t" + String(repeating: "x", count: 300)
        let res = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon", leaseID: "0", reason: dirtyReason), peerPID: 1001)
        XCTAssertTrue(res.ok)
        let storedReason = try XCTUnwrap(res.activeLeases.first?.reason)
        XCTAssertLessThanOrEqual(storedReason.count, 256)
        XCTAssertFalse(storedReason.contains("\n"))
        XCTAssertFalse(storedReason.contains("\r"))

        for idx in 1..<SleepLeaseLedger.maxLeasesPerOwner {
            XCTAssertTrue(ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon", leaseID: "\(idx)"), peerPID: 1001).ok)
        }
        let capped = ledger.handle(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon", leaseID: "overflow"), peerPID: 1001)
        XCTAssertFalse(capped.ok)
    }
}
