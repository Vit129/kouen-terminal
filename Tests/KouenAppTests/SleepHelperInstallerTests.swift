import Darwin
import Foundation
import XCTest
@testable import KouenApp
import KouenIPC

private final class MockSleepHelperBackend: SleepHelperInstallBackend, @unchecked Sendable {
    private let lock = NSLock()

    var bundlePath: URL
    var stagingRoot: URL
    var eligibleForSM = true
    var serviceStatus: AppServiceRegistrationStatus = .notRegistered
    var registerError: Error?
    var registerPostStatus: AppServiceRegistrationStatus = .enabled
    var pingResponse: SleepLeaseResponse?
    var hasFallbackPlist = false
    var hasLegacyArtifacts = false
    var appleScriptResult: AppleScriptExecutionResult = .succeeded("")

    private(set) var registerCalls = 0
    private(set) var openLoginItemsCalls = 0
    private(set) var executedScripts: [String] = []

    init(bundlePath: URL, stagingRoot: URL) {
        self.bundlePath = bundlePath
        self.stagingRoot = stagingRoot
    }

    func bundleURL() -> URL { lock.lock(); defer { lock.unlock() }; return bundlePath }
    func stagingRootURL() -> URL { lock.lock(); defer { lock.unlock() }; return stagingRoot }
    func isBundleEligibleForSMAppService(bundleURL: URL) -> Bool { lock.lock(); defer { lock.unlock() }; return eligibleForSM }
    func appServiceStatus() -> AppServiceRegistrationStatus { lock.lock(); defer { lock.unlock() }; return serviceStatus }

    func registerAppService() throws {
        lock.lock()
        defer { lock.unlock() }
        registerCalls += 1
        if let registerError { throw registerError }
        serviceStatus = registerPostStatus
    }

    func unregisterAppService() throws {
        lock.lock()
        defer { lock.unlock() }
        serviceStatus = .notRegistered
    }

    func openLoginItemsSettings() {
        lock.lock()
        openLoginItemsCalls += 1
        lock.unlock()
    }

    func pingHelperSocket() -> SleepLeaseResponse? {
        lock.lock()
        defer { lock.unlock() }
        return pingResponse
    }

    func fallbackPlistExists() -> Bool { lock.lock(); defer { lock.unlock() }; return hasFallbackPlist }
    func legacyArtifactsExist() -> Bool { lock.lock(); defer { lock.unlock() }; return hasLegacyArtifacts }

    func runAppleScript(_ source: String) -> AppleScriptExecutionResult {
        lock.lock()
        defer { lock.unlock() }
        executedScripts.append(source)
        return appleScriptResult
    }
}

@MainActor
final class SleepHelperInstallerTests: XCTestCase {
    private func makeBundleFixture(createSymlinkHelper: Bool = false) throws -> (root: URL, bundle: URL, staging: URL) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("kouen-installer-test-\(UUID().uuidString)", isDirectory: true)
        let bundle = root.appendingPathComponent("Kouen.app", isDirectory: true)
        let macOSDir = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let launchDir = bundle.appendingPathComponent("Contents/Library/LaunchDaemons", isDirectory: true)
        let staging = root.appendingPathComponent("AppSupport", isDirectory: true)

        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: launchDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        let helperURL = macOSDir.appendingPathComponent("KouenSleepHelper")
        if createSymlinkHelper {
            let target = root.appendingPathComponent("evil-target")
            try Data("#!/bin/sh\n".utf8).write(to: target)
            try fm.createSymbolicLink(at: helperURL, withDestinationURL: target)
        } else {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helperURL)
        }
        try Data("<plist/>".utf8).write(to: launchDir.appendingPathComponent(LiveSleepHelperInstallBackend.helperPlistName))
        return (root, bundle, staging)
    }

    func test_TS_2516_FE_IT_smAppServiceApprovalFallbackAndSilentCancel() async throws {
        let fixture = try makeBundleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        // 1. SMAppService -> requiresApproval opens Login Items and transitions to ready once enabled & pinging
        let backend = MockSleepHelperBackend(bundlePath: fixture.bundle, stagingRoot: fixture.staging)
        backend.eligibleForSM = true
        backend.registerPostStatus = .requiresApproval
        let installer = SleepHelperInstaller(backend: backend)

        let res1 = await installer.installOrEnable()
        XCTAssertEqual(res1, .requiresApproval)
        XCTAssertEqual(backend.openLoginItemsCalls, 1)
        XCTAssertEqual(installer.lastState, .requiresApproval)
        XCTAssertNil(installer.lastErrorMessage)

        backend.serviceStatus = .enabled
        backend.pingResponse = SleepLeaseResponse(ok: true, desiredSleepDisabled: false, kernelSleepDisabled: false, thermalCritical: false, activeLeases: [])
        let approvedState = await installer.refreshState()
        XCTAssertEqual(approvedState, .ready)

        // 2. Non-signed/ad-hoc bundle falls back to AppleScript prompt; -128 cancel stays silent
        backend.eligibleForSM = false
        backend.pingResponse = nil
        backend.serviceStatus = .notRegistered
        backend.appleScriptResult = .cancelledByUser

        let res2 = await installer.installOrEnable()
        XCTAssertEqual(res2, .cancelled)
        XCTAssertEqual(backend.executedScripts.count, 1)
        XCTAssertNil(installer.lastErrorMessage, "Error -128 cancel must stay silent with zero error banner")

        // 3. Fallback succeeds cleanly
        backend.appleScriptResult = .succeeded("")
        let res3 = await installer.installOrEnable()
        XCTAssertEqual(res3, .installedViaAdminFallback)
        XCTAssertNil(installer.lastErrorMessage)
    }

    func test_TS_2524_FE_BL_adminScriptEscapesHostilePathsAndRejectsSymlink() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("hostile 'quote' $(id) \"dbl\" \\slash `tick` ;rm", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let helperURL = root.appendingPathComponent("KouenSleepHelper")
        let plistURL = root.appendingPathComponent("test.plist")
        try Data("#!/bin/sh\n".utf8).write(to: helperURL)
        try Data("<plist/>".utf8).write(to: plistURL)

        let script = try SleepHelperInstaller.buildValidatedAdminInstallScript(
            helperBinaryURL: helperURL,
            stagedPlistURL: plistURL
        )
        XCTAssertTrue(script.hasPrefix("do shell script \""))
        XCTAssertTrue(script.hasSuffix("\" with administrator privileges"))
        XCTAssertTrue(SleepHelperInstaller.posixSingleQuote(helperURL.path).contains("'\\''quote'\\''"))
        XCTAssertTrue(script.contains("'\\\\''quote'\\\\''"))
        XCTAssertTrue(script.contains("\\\"dbl\\\""))
        XCTAssertTrue(script.contains("\\\\slash"))
        XCTAssertTrue(script.contains("$(id)"))
        // Inside POSIX single quotes inside AppleScript double quotes, `'` and `"` cannot break out

        // Symlink helper binary must be rejected via lstat before script construction
        let symlinkHelper = root.appendingPathComponent("SymlinkHelper")
        try fm.createSymbolicLink(at: symlinkHelper, withDestinationURL: helperURL)
        XCTAssertThrowsError(
            try SleepHelperInstaller.buildValidatedAdminInstallScript(
                helperBinaryURL: symlinkHelper,
                stagedPlistURL: plistURL
            )
        ) { error in
            guard case SleepHelperInstallerError.symlinkRejected = error else {
                return XCTFail("Expected symlinkRejected, got \(error)")
            }
        }
    }

    func test_TS_2525_FE_BL_privateStagingDirAndLegacyCleanupCommands() throws {
        let fixture = try makeBundleFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let stagingDir = try SleepHelperInstaller.createPrivateStagingDirectory(parent: fixture.staging)
        var st = stat()
        XCTAssertEqual(lstat(stagingDir.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700, "Staging dir must be private 0700 to block sibling-user symlink swapping")
        XCTAssertTrue(stagingDir.lastPathComponent.hasPrefix(".helper-staging-"))

        let plistURL = stagingDir.appendingPathComponent(LiveSleepHelperInstallBackend.helperPlistName)
        try Data(SleepHelperInstaller.buildFallbackLaunchDaemonPlist(executablePath: "/Library/PrivilegedHelperTools/com.vit129.kouen.sleep-helper").utf8)
            .write(to: plistURL)

        let helperURL = fixture.bundle.appendingPathComponent("Contents/MacOS/KouenSleepHelper")
        let script = try SleepHelperInstaller.buildValidatedAdminInstallScript(
            helperBinaryURL: helperURL,
            stagedPlistURL: plistURL
        )
        XCTAssertTrue(script.contains("/Library/PrivilegedHelperTools/kouen-pmset"))
        XCTAssertTrue(script.contains("/etc/sudoers.d/kouen-pmset"))
        XCTAssertTrue(script.contains("rm -f '/Library/PrivilegedHelperTools/kouen-pmset' '/etc/sudoers.d/kouen-pmset'"))
        XCTAssertTrue(script.contains("/bin/launchctl bootstrap system '/Library/LaunchDaemons/com.vit129.kouen.sleep-helper.plist'"))
    }
}
