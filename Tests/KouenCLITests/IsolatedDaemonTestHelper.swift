import Foundation
import XCTest

/// Manages an isolated `KouenDaemon` child process bound to a short temporary `KOUEN_HOME`
/// directory (and its `<KOUEN_HOME>/kouen.sock` control socket) so CLI E2E tests never touch
/// any live user daemon or `~/Library/Application Support/Kouen`.
final class IsolatedDaemonTestHelper {
    struct CommandResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    enum HelperError: Error, LocalizedError {
        case executableNotFound(String)
        case daemonExitedEarly(status: Int32, log: String)
        case daemonReadyTimeout(log: String)

        var errorDescription: String? {
            switch self {
            case let .executableNotFound(name):
                return "Could not find or build executable '\(name)'"
            case let .daemonExitedEarly(status, log):
                return "Isolated KouenDaemon exited early with status \(status).\nLog:\n\(log)"
            case let .daemonReadyTimeout(log):
                return "Timed out waiting for isolated KouenDaemon to respond to ping.\nLog:\n\(log)"
            }
        }
    }

    let homeDirectory: URL
    let socketURL: URL
    let cliURL: URL
    let daemonURL: URL

    private var daemonProcess: Process?
    private let logFileURL: URL

    private static let buildLock = NSLock()
    nonisolated(unsafe) private static var cachedExecutables: [String: URL] = [:]

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    init(prefix: String = "kdt") throws {
        // Keep the root short so `<home>/kouen.sock` stays well below `sockaddr_un.sun_path`
        // (104 bytes on Darwin, 108 on Linux).
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        self.homeDirectory = dir
        self.socketURL = dir.appendingPathComponent("kouen.sock")
        self.logFileURL = dir.appendingPathComponent("daemon-test.log")
        self.cliURL = try Self.findOrBuildExecutable(named: "kouen-cli")
        self.daemonURL = try Self.findOrBuildExecutable(named: "KouenDaemon")
    }

    deinit {
        stop()
    }

    /// Starts `KouenDaemon` against `homeDirectory` and waits until `kouen-cli ping` succeeds.
    func start(timeout: TimeInterval = 10.0) throws {
        guard daemonProcess == nil else { return }

        FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: logFileURL)

        let process = Process()
        process.executableURL = daemonURL
        process.environment = isolatedEnvironment()
        process.standardOutput = logHandle
        process.standardError = logHandle

        try process.run()
        try? logHandle.close()
        self.daemonProcess = process

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !process.isRunning {
                let log = (try? String(contentsOf: logFileURL, encoding: .utf8)) ?? ""
                throw HelperError.daemonExitedEarly(status: process.terminationStatus, log: log)
            }
            if let result = try? runCLI(["ping"]), result.exitCode == 0 {
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        let log = (try? String(contentsOf: logFileURL, encoding: .utf8)) ?? ""
        stop()
        throw HelperError.daemonReadyTimeout(log: log)
    }

    /// Terminates the isolated `KouenDaemon` process (SIGTERM, escalating to SIGKILL if needed)
    /// and removes the temporary `KOUEN_HOME` directory.
    func stop() {
        if let process = daemonProcess {
            if process.isRunning {
                process.terminate()
                let deadline = Date().addingTimeInterval(3.0)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    process.waitUntilExit()
                }
            }
            daemonProcess = nil
        }
        try? FileManager.default.removeItem(at: homeDirectory)
    }

    /// Runs `kouen-cli` with `KOUEN_HOME` pinned to `homeDirectory`.
    func runCLI(_ arguments: [String], currentDirectoryURL: URL? = nil) throws -> CommandResult {
        try Self.runProcess(
            cliURL,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: isolatedEnvironment()
        )
    }

    /// Runs an arbitrary executable (e.g. `git`) with optional working directory and environment.
    static func runProcess(
        _ executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil
    ) throws -> CommandResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }
        if let environment {
            process.environment = environment
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return CommandResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }

    private func isolatedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["KOUEN_HOME"] = homeDirectory.path
        return env
    }

    private static func findOrBuildExecutable(named name: String) throws -> URL {
        buildLock.lock()
        defer { buildLock.unlock() }

        if let cached = cachedExecutables[name], FileManager.default.isExecutableFile(atPath: cached.path) {
            return cached
        }

        let sibling = Bundle(for: IsolatedDaemonTestHelper.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            cachedExecutables[name] = sibling
            return sibling
        }

        let swiftURL = URL(fileURLWithPath: "/usr/bin/swift")
        let build = try runProcess(
            swiftURL,
            arguments: ["build", "--product", name],
            currentDirectoryURL: repoRoot
        )
        guard build.exitCode == 0 else {
            XCTFail("swift build --product \(name) failed: \(build.stderr)")
            throw HelperError.executableNotFound(name)
        }

        let binPath = try runProcess(
            swiftURL,
            arguments: ["build", "--show-bin-path"],
            currentDirectoryURL: repoRoot
        )
        guard binPath.exitCode == 0 else {
            XCTFail("swift build --show-bin-path failed: \(binPath.stderr)")
            throw HelperError.executableNotFound(name)
        }

        let dir = binPath.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let executable = URL(fileURLWithPath: dir).appendingPathComponent(name)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw HelperError.executableNotFound(name)
        }
        cachedExecutables[name] = executable
        return executable
    }
}
