#if os(macOS)
import Darwin
import Foundation
import XCTest
import KouenCore
@testable import KouenDaemonCore

final class DaemonChildFDLeakTests: XCTestCase {
    private var testHome: URL?
    private var previousHome: String?

    override func setUpWithError() throws {
        previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        // Short path under /tmp so kouen.sock fits Unix domain socket sun_path (max 103 bytes).
        let home = URL(fileURLWithPath: "/tmp/cfd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        testHome = home
        setenv("KOUEN_HOME", home.path, 1)
        try KouenPaths.ensureDirectories()
    }

    override func tearDownWithError() throws {
        if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
        if let testHome { try? FileManager.default.removeItem(at: testHome) }
    }

    private func openFDs() -> Set<Int32> {
        let needed = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        let stride = Int32(MemoryLayout<proc_fdinfo>.stride)
        let cap = needed + 32 * stride
        var buf = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(cap / stride))
        let actual = buf.withUnsafeMutableBytes {
            proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard actual > 0 else { return [] }
        return Set(buf.prefix(Int(actual / stride)).map(\.proc_fd))
    }

    private func isCloseOnExec(_ fd: Int32) -> Bool {
        let flags = fcntl(fd, F_GETFD, 0)
        return flags >= 0 && (flags & FD_CLOEXEC) != 0
    }

    private static func captureOutput(from pty: RealPty, until marker: String, timeout: TimeInterval = 5) -> String {
        let lock = NSLock()
        var buffer = ""
        let done = DispatchSemaphore(value: 0)
        var signaled = false
        pty.onOutput = { data in
            let chunk = String(decoding: data, as: UTF8.self)
            lock.lock()
            buffer.append(chunk)
            let hit = buffer.contains(marker)
            let shouldSignal = hit && !signaled
            if shouldSignal { signaled = true }
            lock.unlock()
            if shouldSignal { done.signal() }
        }
        pty.start()
        _ = done.wait(timeout: .now() + timeout)
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    func test_spawnOnPTY_doesNotInheritDaemonFDs_andKeepsControllingTTYAndJobControl() throws {
        // Low non-CLOEXEC sentinel pipe.
        var pipeFDs: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&pipeFDs), 0)
        defer {
            close(pipeFDs[0])
            close(pipeFDs[1])
        }
        let lowSentinel = pipeFDs[1]
        XCTAssertFalse(isCloseOnExec(lowSentinel))

        // Sparse high non-CLOEXEC sentinel FD above 4096 to verify the close bound covers the real table.
        let highTarget = Int32(min(max(getdtablesize() - 32, 5000), 12000))
        let highSentinel = dup2(lowSentinel, highTarget)
        XCTAssertEqual(highSentinel, highTarget)
        defer { if highSentinel >= 0 { close(highSentinel) } }
        XCTAssertFalse(isCloseOnExec(highSentinel))

        // Start a real DaemonServer and connect a persistent client so listener + client sockets are open.
        let server = DaemonServer()
        try server.start()
        defer { server.stop() }
        let clientFD = try EndpointConnector.connect(.unix(path: KouenPaths.socketURL.path))
        defer { close(clientFD) }
        Thread.sleep(forTimeInterval: 0.1)

        // Open a first PTY pane so a prior PTY master FD exists in the parent.
        let paneA = try RealPty(
            id: "pane-a-\(UUID().uuidString)",
            cwd: try XCTUnwrap(testHome).path,
            shell: "/bin/sh"
        )
        defer { paneA.close() }

        let beforeB = openFDs()
        let paneB = try RealPty(
            id: "pane-b-\(UUID().uuidString)",
            cwd: try XCTUnwrap(testHome).path,
            shell: "/bin/sh"
        )
        defer { paneB.close() }

        // Ask the shell in Pane B to report open FDs >= 3, controlling tty, and job control.
        let marker = "__KOUEN_FD_DONE__"
        let cmd = [
            "set +H",
            "printf 'TTY=%s\\n' \"$(tty 2>&1)\"",
            "if set -m; then (/bin/sleep 0.05 & wait); printf 'JOB=%s\\n' \"$?\"; else printf 'JOB=FAIL\\n'; fi",
            "OPEN=\"\"",
            "for fd in \(lowSentinel) \(highSentinel); do if (echo x >&\"$fd\") 2>/dev/null; then OPEN=\"$OPEN $fd\"; fi; done",
            "printf 'LEAKED_SENTINELS=[%s]\\n' \"$OPEN\"",
            "printf 'ALL_FDS=%s\\n' \"$(/bin/ls /dev/fd | tr '\\n' ',')\"",
            "printf '__KOUEN_FD_%s__\\n' DONE"
        ].joined(separator: "; ") + "\n"

        let outputTask = DispatchQueue.global().asyncResult {
            Self.captureOutput(from: paneB, until: marker, timeout: 6)
        }
        Thread.sleep(forTimeInterval: 0.15)
        paneB.write(Data(cmd.utf8))
        let output = outputTask.value

        XCTAssertTrue(output.contains(marker), "Timed out waiting for shell output: \(output)")
        XCTAssertTrue(output.contains("TTY=/dev/tty"), "Expected controlling terminal in output: \(output)")
        XCTAssertTrue(output.contains("JOB=0"), "Expected working job control in output: \(output)")
        XCTAssertTrue(output.contains("LEAKED_SENTINELS=[]"), "Child inherited sentinel FDs: \(output)")

        // Check none of the parent's FDs >= 4 (except single /dev/fd dir fd `ls` opens) leaked.
        if let range = output.range(of: "ALL_FDS=") {
            let line = output[range.upperBound...].prefix { $0 != "\r" && $0 != "\n" }
            let reported = Set(line.split(separator: ",").compactMap { Int32($0) }.filter { $0 >= 3 })
            // `ls /dev/fd` itself holds one directory fd while reading /dev/fd; exclude only if count <= 1 and not a sentinel.
            let leakedSentinels = reported.intersection([lowSentinel, highSentinel])
            XCTAssertTrue(leakedSentinels.isEmpty, "Child /dev/fd contained sentinel FDs \(leakedSentinels); all=\(reported)")
            let unexpected = reported.intersection(beforeB).subtracting([3])
            XCTAssertTrue(unexpected.isEmpty, "Child inherited parent FDs \(unexpected); reported=\(reported)")
        } else {
            XCTFail("Missing ALL_FDS line in output: \(output)")
        }

        // Verify the low sentinel pipe received zero bytes from the child.
        let prevFlags = fcntl(pipeFDs[0], F_GETFL, 0)
        _ = fcntl(pipeFDs[0], F_SETFL, prevFlags | O_NONBLOCK)
        var byte: UInt8 = 0
        let n = Darwin.read(pipeFDs[0], &byte, 1)
        XCTAssertLessThanOrEqual(n, 0, "Child wrote through inherited sentinel pipe!")
    }

    func test_socketsAndPtyMasterHaveCloseOnExecSet() throws {
        let sock = makeUnixStreamSocket()
        XCTAssertGreaterThanOrEqual(sock, 0)
        defer { close(sock) }
        XCTAssertTrue(isCloseOnExec(sock), "makeUnixStreamSocket() must set FD_CLOEXEC")

        let fdsBeforePty = openFDs()
        let pty = try RealPty(
            id: "cloexec-\(UUID().uuidString)",
            cwd: try XCTUnwrap(testHome).path,
            shell: "/bin/sh"
        )
        defer { pty.close() }
        let ptyFDs = openFDs().subtracting(fdsBeforePty)
        XCTAssertFalse(ptyFDs.isEmpty, "Expected RealPty to open a master fd")
        for fd in ptyFDs {
            XCTAssertTrue(isCloseOnExec(fd), "RealPty master fd \(fd) must have FD_CLOEXEC set")
        }
        // Confirm newly opened FDs for DaemonServer (listener + accepted client) are FD_CLOEXEC.
        let fdsBeforeServer = openFDs()
        let server = DaemonServer()
        try server.start()
        defer { server.stop() }
        let clientFD = try EndpointConnector.connect(.unix(path: KouenPaths.socketURL.path))
        defer { close(clientFD) }
        Thread.sleep(forTimeInterval: 0.1)
        let fdsAfterServer = openFDs().subtracting(fdsBeforeServer).subtracting([clientFD])
        let newSockets = fdsAfterServer.filter { fd in
            var sockType: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            return getsockopt(fd, SOL_SOCKET, SO_TYPE, &sockType, &len) == 0
        }
        XCTAssertGreaterThanOrEqual(newSockets.count, 2, "Expected listener + accepted client sockets; found \(newSockets)")
        for fd in newSockets {
            XCTAssertTrue(isCloseOnExec(fd), "DaemonServer socket fd \(fd) must have FD_CLOEXEC set")
        }
    }

    func test_measurePtySpawnLatency() throws {
        let cwd = try XCTUnwrap(testHome).path
        var timesMs: [Double] = []
        for i in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            let pty = try RealPty(id: "bench-\(i)-\(UUID().uuidString)", cwd: cwd, shell: "/bin/sh")
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
            timesMs.append(elapsedMs)
            pty.close()
        }
        let avg = timesMs.reduce(0, +) / Double(timesMs.count)
        print("KOUEN_SPAWN_LATENCY_MS=\(timesMs.map { String(format: "%.3f", $0) }.joined(separator: ",")) AVG=\(String(format: "%.3f", avg))")
        XCTAssertLessThan(avg, 50.0, "PTY spawn latency unexpectedly high: \(avg) ms")
    }
}

private extension DispatchQueue {
    func asyncResult<T: Sendable>(_ work: @escaping @Sendable () -> T) -> ResultBox<T> {
        let box = ResultBox<T>()
        async {
            box.set(work())
        }
        return box
    }
}

private final class ResultBox<T: Sendable>: @unchecked Sendable {
    private let sem = DispatchSemaphore(value: 0)
    private var storage: T?
    func set(_ value: T) {
        storage = value
        sem.signal()
    }
    var value: T {
        sem.wait()
        return storage!
    }
}
#endif
