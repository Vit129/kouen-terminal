import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum PrecheckResult: Sendable, Equatable {
    case passed
    case failed(exitCode: Int32)
    case timedOut
    case launchFailed(String)
}

public enum PrecheckRunner {
    /// Blocking. Call OFF the registry lock.
    public static func run(command: String, cwd: String, timeoutSeconds: Int) -> PrecheckResult {
        let clamped = min(600, max(1, timeoutSeconds))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let sem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            sem.signal()
        }

        do {
            try process.run()
        } catch {
            return .launchFailed(error.localizedDescription)
        }

        let waitResult = sem.wait(timeout: .now() + .seconds(clamped))
        if waitResult == .timedOut {
            // shortcut: kills only the sh process, grandchildren may outlive a timeout; upgrade to a process group (setpgid) if a precheck spawns long-lived children
            process.terminate()
            if sem.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            return .timedOut
        }

        let code = process.terminationStatus
        return code == 0 ? .passed : .failed(exitCode: code)
    }
}
