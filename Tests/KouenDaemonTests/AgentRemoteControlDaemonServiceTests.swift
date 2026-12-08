import XCTest
@testable import KouenDaemonCore
import KouenIPC
import KouenSettings

final class AgentRemoteControlDaemonServiceTests: XCTestCase {
    private final class LogBox: @unchecked Sendable {
        private let lock = NSLock()
        private var logs: [String] = []
        func append(_ log: String) {
            lock.lock()
            logs.append(log)
            lock.unlock()
        }
        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return logs.count
        }
    }

    func testResolveExecutable() {
        XCTAssertNotNil(AgentRemoteControlDaemonService.resolveExecutable(named: "which"))
        XCTAssertNotNil(AgentRemoteControlDaemonService.resolveExecutable(named: "sh"))
        XCTAssertNil(AgentRemoteControlDaemonService.resolveExecutable(named: "non_existent_binary_xyz_123"))
    }

    func testServiceIdempotent() {
        let service = AgentRemoteControlDaemonService()
        let box = LogBox()
        let settings = KouenSettings()

        // Call twice — should be safe and idempotent
        service.startConfiguredDaemons(settings: settings) { box.append($0) }
        let countAfterFirst = box.count
        service.startConfiguredDaemons(settings: settings) { box.append($0) }
        XCTAssertEqual(box.count, countAfterFirst, "Repeated calls must not re-spawn daemons")
    }

    func testStopRacingWithSpawnDaemonTerminatesProcessAndDoesNotTrackIt() {
        final class ProcessBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _process: Process?
            var process: Process? {
                get { lock.lock(); defer { lock.unlock() }; return _process }
                set { lock.lock(); defer { lock.unlock() }; _process = newValue }
            }
        }

        let service = AgentRemoteControlDaemonService()
        let box = ProcessBox()
        let spawnedSem = DispatchSemaphore(value: 0)
        let proceedSem = DispatchSemaphore(value: 0)

        service.onBeforeRegisterProcessForTesting = { process in
            box.process = process
            spawnedSem.signal()
            _ = proceedSem.wait(timeout: .now() + 5.0)
        }

        service.enqueueDaemonForTesting(executable: "/bin/sleep", arguments: ["30"])
        XCTAssertEqual(spawnedSem.wait(timeout: .now() + 5.0), .success, "spawnDaemon should have started /bin/sleep")

        // stop() runs after process.run() but before runningProcesses.append(process).
        service.stop()
        proceedSem.signal()

        let spawnedProcess = box.process
        defer {
            if let p = spawnedProcess, p.isRunning {
                kill(p.processIdentifier, SIGKILL)
            }
        }

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline, let p = spawnedProcess, p.isRunning {
            Thread.sleep(forTimeInterval: 0.02)
        }

        XCTAssertEqual(spawnedProcess?.isRunning, false, "Process spawned before stop() must be terminated")
        XCTAssertEqual(service.runningProcessCountForTesting, 0, "stop()-raced process must not be appended to runningProcesses")
    }
}
