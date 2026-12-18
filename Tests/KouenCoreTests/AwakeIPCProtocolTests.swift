#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import XCTest
@testable import KouenCore
import KouenIPC

final class AwakeIPCProtocolTests: XCTestCase {
    func test_TS_2513_BE_IT_ipcV23AwakeContractsAndSleepHelperSocketRoundTrip() throws {
        XCTAssertEqual(ipcProtocolVersion, 23)

        let snap = AwakeStatusSnapshot(
            idleSleepHeld: true,
            closedLidLeaseHeld: true,
            kernelSleepDisabled: true,
            hasKernelDrift: false,
            activeReasons: ["Claude Code working", "Manual 15m"],
            manualMode: .forDuration(seconds: 900),
            manualRemainingSeconds: 895,
            pauseReasons: [],
            helperState: .ready,
            thermalStateLabel: "Nominal",
            batteryPercent: 85,
            isOnAC: true,
            activeLeases: [AwakeLeaseSummary(ownerKey: "daemon:1", leaseID: "daemon-awake", reason: "Claude", expiresAt: Date())]
        )

        let requests: [IPCRequest] = [
            .getAwakeStatus,
            .setManualAwake(.forDuration(seconds: 900)),
            .setTransientActivityHint(source: "osc-progress", active: true, reasons: ["Build"]),
            .reloadAwakeSettings,
            .resetStuckSleepDisabled
        ]
        for req in requests {
            var buf = try IPCCodec.encode(IPCEnvelope(request: req))
            let decoded = try IPCCodec.decodeRequest(from: &buf)
            XCTAssertNotNil(decoded?.request)
        }
        var replyBuf = try IPCCodec.encode(IPCReply(response: .awakeStatus(snap)))
        let decodedReply = try IPCCodec.decodeReply(from: &replyBuf)
        guard case let .awakeStatus(roundTripped)? = decodedReply?.response else {
            return XCTFail("Expected awakeStatus reply")
        }
        XCTAssertEqual(roundTripped.activeReasons, snap.activeReasons)
        XCTAssertEqual(roundTripped.helperState, .ready)

        // End-to-end Unix socket client -> server round-trip using SleepHelperClient (macOS-only in SleepHelperClient.send)
        #if os(macOS)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-sh-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let sockPath = tempDir.appendingPathComponent("helper.sock").path

        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        defer { close(listenFD) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathCap = MemoryLayout.size(ofValue: addr.sun_path)
        sockPath.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                let dest = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
                strncpy(dest, cstr, sunPathCap - 1)
            }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listenFD, 8), 0)

        let serverQueue = DispatchQueue(label: "test.sleep-helper.socket")
        let served = expectation(description: "served 3 RPC requests")
        served.expectedFulfillmentCount = 3
        serverQueue.async {
            var active = false
            for _ in 0..<3 {
                let cfd = accept(listenFD, nil, nil)
                guard cfd >= 0 else { continue }
                var buf = Data()
                var tmp = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = read(cfd, &tmp, tmp.count)
                    if n <= 0 { break }
                    buf.append(contentsOf: tmp.prefix(n))
                    var offset = 0
                    if let payload = try? IPCCodec.extractPayload(from: buf, at: &offset),
                       let req = try? JSONDecoder().decode(SleepLeaseRequest.self, from: payload) {
                        if req.action == .acquireOrRenew { active = true }
                        if req.action == .release { active = false }
                        let leases = active ? [AwakeLeaseSummary(ownerKey: req.ownerKey, leaseID: req.leaseID ?? "work", reason: req.reason ?? "", expiresAt: Date().addingTimeInterval(60))] : []
                        let resp = SleepLeaseResponse(ok: true, desiredSleepDisabled: active, kernelSleepDisabled: active, thermalCritical: false, activeLeases: leases)
                        if let encoded = try? IPCCodec.encode(resp) {
                            _ = encoded.withUnsafeBytes { write(cfd, $0.baseAddress!, encoded.count) }
                        }
                        break
                    }
                }
                close(cfd)
                served.fulfill()
            }
        }

        let client = SleepHelperClient(socketPath: sockPath)
        let r1 = try client.send(SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "daemon:test", leaseID: "work", reason: "Build"))
        XCTAssertTrue(r1.ok)
        XCTAssertTrue(r1.desiredSleepDisabled)

        let r2 = try XCTUnwrap(client.ping(timeout: 1.0))
        XCTAssertEqual(r2.activeLeases.count, 1)

        let r3 = try client.send(SleepLeaseRequest(action: .release, ownerKey: "daemon:test", leaseID: "work"))
        XCTAssertTrue(r3.ok)
        XCTAssertFalse(r3.desiredSleepDisabled)

        wait(for: [served], timeout: 3.0)
        #endif
    }
}
