import AppKit
import Darwin
import Foundation
import KouenCore
import KouenIPC
import Security
import ServiceManagement

public enum AppServiceRegistrationStatus: String, Sendable, Equatable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
}

public enum AppleScriptExecutionResult: Sendable, Equatable {
    case succeeded(String)
    case cancelledByUser
    case failed(code: Int, message: String)
}

public enum SleepHelperInstallActionResult: Sendable, Equatable {
    case ready
    case requiresApproval
    case installedViaAdminFallback
    case cancelled
    case failed(String)
}

public enum SleepHelperInstallerError: Error, Equatable, Sendable {
    case missingBundleResource(String)
    case symlinkRejected(String)
    case nonRegularFile(String)
    case adminScriptFailed(Int, String)
}

public protocol SleepHelperInstallBackend: Sendable {
    func bundleURL() -> URL
    func stagingRootURL() -> URL
    func isBundleEligibleForSMAppService(bundleURL: URL) -> Bool
    func appServiceStatus() -> AppServiceRegistrationStatus
    func registerAppService() throws
    func unregisterAppService() throws
    func openLoginItemsSettings()
    func pingHelperSocket() -> SleepLeaseResponse?
    func fallbackPlistExists() -> Bool
    func legacyArtifactsExist() -> Bool
    func runAppleScript(_ source: String) -> AppleScriptExecutionResult
}

public final class LiveSleepHelperInstallBackend: SleepHelperInstallBackend, @unchecked Sendable {
    public static let helperPlistName = "com.vit129.kouen.sleep-helper.plist"
    public static let installedDaemonPlistPath = "/Library/LaunchDaemons/com.vit129.kouen.sleep-helper.plist"
    public static let installedHelperBinaryPath = "/Library/PrivilegedHelperTools/com.vit129.kouen.sleep-helper"

    private let client: SleepHelperClientProtocol

    public init(client: SleepHelperClientProtocol = SleepHelperClient()) {
        self.client = client
    }

    public func bundleURL() -> URL {
        Bundle.main.bundleURL
    }

    public func stagingRootURL() -> URL {
        KouenPaths.applicationSupport
    }

    public func isBundleEligibleForSMAppService(bundleURL: URL) -> Bool {
        guard bundleURL.pathExtension == "app" else { return false }
        let fm = FileManager.default
        let helper = bundleURL.appendingPathComponent("Contents/MacOS/KouenSleepHelper")
        let plist = bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons/\(Self.helperPlistName)")
        guard fm.fileExists(atPath: helper.path), fm.fileExists(atPath: plist.path) else {
            return false
        }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        var infoCF: CFDictionary?
        let status = SecCodeCopySigningInformation(
            code,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        )
        guard status == errSecSuccess, let info = infoCF as? [String: Any] else {
            return false
        }
        let rawFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let isAdhoc = (rawFlags & SecCodeSignatureFlags.adhoc.rawValue) != 0
        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        return !isAdhoc && (teamID?.isEmpty == false)
    }

    public func appServiceStatus() -> AppServiceRegistrationStatus {
        let status = SMAppService.daemon(plistName: Self.helperPlistName).status
        switch status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    public func registerAppService() throws {
        try SMAppService.daemon(plistName: Self.helperPlistName).register()
    }

    public func unregisterAppService() throws {
        try SMAppService.daemon(plistName: Self.helperPlistName).unregister()
    }

    public func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    public func pingHelperSocket() -> SleepLeaseResponse? {
        client.ping(timeout: 0.4)
    }

    public func fallbackPlistExists() -> Bool {
        FileManager.default.fileExists(atPath: Self.installedDaemonPlistPath)
    }

    public func legacyArtifactsExist() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: SleepHelperClient.legacyHelperPath)
            || fm.fileExists(atPath: SleepHelperClient.legacySudoersPath)
    }

    public func runAppleScript(_ source: String) -> AppleScriptExecutionResult {
        var errorInfo: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            return .failed(code: -1, message: "Invalid AppleScript source")
        }
        let descriptor = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let code = (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? -1
            if code == -128 {
                return .cancelledByUser
            }
            let message = (errorInfo[NSAppleScript.errorMessage] as? String)
                ?? (errorInfo[NSAppleScript.errorBriefMessage] as? String)
                ?? "Administrator authorization failed (\(code))"
            return .failed(code: code, message: message)
        }
        return .succeeded(descriptor.stringValue ?? "")
    }
}

/// Manages zero-terminal installation, approval observation, fallback admin setup,
/// and removal of `KouenSleepHelper`. Heavy/socket checks run off `@MainActor`.
@MainActor
public final class SleepHelperInstaller {
    public static let shared = SleepHelperInstaller()

    private let backend: any SleepHelperInstallBackend
    private let onStateChanged: (@MainActor (ClosedLidHelperState) -> Void)?
    nonisolated(unsafe) private var becomeActiveObserver: NSObjectProtocol?
    nonisolated(unsafe) private var approvalPollTask: Task<Void, Never>?

    public private(set) var lastState: ClosedLidHelperState = .notInstalled
    public private(set) var lastErrorMessage: String?

    public init(
        backend: any SleepHelperInstallBackend = LiveSleepHelperInstallBackend(),
        onStateChanged: (@MainActor (ClosedLidHelperState) -> Void)? = nil
    ) {
        self.backend = backend
        self.onStateChanged = onStateChanged
    }

    deinit {
        if let obs = becomeActiveObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        approvalPollTask?.cancel()
    }

    public func refreshState() async -> ClosedLidHelperState {
        let backend = self.backend
        let state = await Task.detached(priority: .utility) {
            Self.evaluateStateOffMain(using: backend)
        }.value
        applyState(state)
        return state
    }

    public func installOrEnable() async -> SleepHelperInstallActionResult {
        lastErrorMessage = nil
        let backend = self.backend
        let bundleURL = backend.bundleURL()

        let outcome: SleepHelperInstallActionResult = await Task.detached(priority: .userInitiated) {
            Self.performInstallOffMain(using: backend, bundleURL: bundleURL)
        }.value

        switch outcome {
        case .requiresApproval:
            startApprovalWatcher()
        case .ready, .installedViaAdminFallback:
            stopApprovalWatcher()
        case .cancelled:
            // User dismissed the auth prompt (-128); leave UI calm without error banner.
            break
        case let .failed(msg):
            lastErrorMessage = msg
        }

        _ = await refreshState()
        return outcome
    }

    public func openApprovalSettings() {
        backend.openLoginItemsSettings()
        startApprovalWatcher()
    }

    public func uninstall() async -> SleepHelperInstallActionResult {
        lastErrorMessage = nil
        stopApprovalWatcher()
        let backend = self.backend
        let result: SleepHelperInstallActionResult = await Task.detached(priority: .userInitiated) {
            if backend.appServiceStatus() == .enabled || backend.appServiceStatus() == .requiresApproval {
                try? backend.unregisterAppService()
            }
            if backend.fallbackPlistExists() || backend.legacyArtifactsExist() || backend.pingHelperSocket() != nil {
                let script = Self.buildAdminUninstallScript()
                switch backend.runAppleScript(script) {
                case .succeeded:
                    return .ready
                case .cancelledByUser:
                    return .cancelled
                case let .failed(_, msg):
                    return .failed(msg)
                }
            }
            return .ready
        }.value

        if case let .failed(msg) = result {
            lastErrorMessage = msg
        }
        _ = await refreshState()
        return result
    }

    // MARK: - Off-Main Worker Logic

    nonisolated static func evaluateStateOffMain(using backend: any SleepHelperInstallBackend) -> ClosedLidHelperState {
        let pingOk = backend.pingHelperSocket() != nil
        switch backend.appServiceStatus() {
        case .enabled:
            return pingOk ? .ready : .installedUnreachable
        case .requiresApproval:
            return pingOk ? .ready : .requiresApproval
        case .notRegistered, .notFound:
            if pingOk {
                return .ready
            }
            if backend.legacyArtifactsExist() {
                return .legacyHelperPresent
            }
            if backend.fallbackPlistExists() {
                return .installedUnreachable
            }
            return .notInstalled
        }
    }

    nonisolated static func performInstallOffMain(
        using backend: any SleepHelperInstallBackend,
        bundleURL: URL
    ) -> SleepHelperInstallActionResult {
        if backend.isBundleEligibleForSMAppService(bundleURL: bundleURL) {
            do {
                try backend.registerAppService()
                let status = backend.appServiceStatus()
                switch status {
                case .enabled:
                    if waitForSocketReady(using: backend, attempts: 6) {
                        return .ready
                    }
                    return .ready
                case .requiresApproval:
                    backend.openLoginItemsSettings()
                    return .requiresApproval
                case .notRegistered, .notFound:
                    break
                }
            } catch {
                // Fall through to GUI Admin-Prompt fallback when SMAppService cannot register
                // (e.g. modified/re-signed dev bundle or environment restriction).
            }
        }

        let helperURL = bundleURL.appendingPathComponent("Contents/MacOS/KouenSleepHelper")
        let fm = FileManager.default
        guard fm.fileExists(atPath: helperURL.path) else {
            return .failed("Missing KouenSleepHelper binary in \(bundleURL.lastPathComponent)")
        }

        let stagingDir: URL
        do {
            stagingDir = try createPrivateStagingDirectory(parent: backend.stagingRootURL())
        } catch {
            return .failed("Failed to create helper staging directory: \(error)")
        }
        defer { try? fm.removeItem(at: stagingDir) }

        let stagedPlistURL = stagingDir.appendingPathComponent(LiveSleepHelperInstallBackend.helperPlistName)
        let plistContent = buildFallbackLaunchDaemonPlist(
            executablePath: LiveSleepHelperInstallBackend.installedHelperBinaryPath
        )
        do {
            try Data(plistContent.utf8).write(to: stagedPlistURL, options: .atomic)
            let script = try buildValidatedAdminInstallScript(
                helperBinaryURL: helperURL,
                stagedPlistURL: stagedPlistURL
            )
            switch backend.runAppleScript(script) {
            case .succeeded:
                _ = waitForSocketReady(using: backend, attempts: 8)
                return .installedViaAdminFallback
            case .cancelledByUser:
                return .cancelled
            case let .failed(_, message):
                return .failed(message)
            }
        } catch let error as SleepHelperInstallerError {
            return .failed("\(error)")
        } catch {
            return .failed("\(error)")
        }
    }

    private nonisolated static func waitForSocketReady(
        using backend: any SleepHelperInstallBackend,
        attempts: Int
    ) -> Bool {
        for _ in 0..<attempts {
            if backend.pingHelperSocket() != nil {
                return true
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        return false
    }

    // MARK: - Hardened Validation, Staging & Escaping

    public nonisolated static func validateRegularNonSymlinkFile(at url: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw SleepHelperInstallerError.missingBundleResource(url.path)
        }
        let kind = st.st_mode & S_IFMT
        if kind == S_IFLNK {
            throw SleepHelperInstallerError.symlinkRejected(url.path)
        }
        guard kind == S_IFREG else {
            throw SleepHelperInstallerError.nonRegularFile(url.path)
        }
    }

    public nonisolated static func createPrivateStagingDirectory(
        parent: URL = KouenPaths.applicationSupport
    ) throws -> URL {
        let fm = FileManager.default
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: ownerOnly)
        try? fm.setAttributes(ownerOnly, ofItemAtPath: parent.path)

        let staging = parent.appendingPathComponent(".helper-staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: ownerOnly)
        try fm.setAttributes(ownerOnly, ofItemAtPath: staging.path)

        var st = stat()
        guard lstat(staging.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              (st.st_mode & 0o777) == 0o700 else {
            throw SleepHelperInstallerError.nonRegularFile(staging.path)
        }
        return staging
    }

    public nonisolated static func posixSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public nonisolated static func escapeForAppleScriptString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    public nonisolated static func buildFallbackLaunchDaemonPlist(executablePath: String) -> String {
        let escapedExec = executablePath
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key>
        \t<string>com.vit129.kouen.sleep-helper</string>
        \t<key>ProgramArguments</key>
        \t<array>
        \t\t<string>\(escapedExec)</string>
        \t</array>
        \t<key>RunAtLoad</key>
        \t<true/>
        \t<key>KeepAlive</key>
        \t<true/>
        \t<key>StandardErrorPath</key>
        \t<string>/var/log/kouen-sleep-helper.err</string>
        </dict>
        </plist>
        """
    }

    public nonisolated static func buildValidatedAdminInstallScript(
        helperBinaryURL: URL,
        stagedPlistURL: URL
    ) throws -> String {
        try validateRegularNonSymlinkFile(at: helperBinaryURL)
        try validateRegularNonSymlinkFile(at: stagedPlistURL)

        let qSrcHelper = posixSingleQuote(helperBinaryURL.path)
        let qSrcPlist = posixSingleQuote(stagedPlistURL.path)
        let qDstHelper = posixSingleQuote(LiveSleepHelperInstallBackend.installedHelperBinaryPath)
        let qDstPlist = posixSingleQuote(LiveSleepHelperInstallBackend.installedDaemonPlistPath)
        let qLegacyHelper = posixSingleQuote(SleepHelperClient.legacyHelperPath)
        let qLegacySudoers = posixSingleQuote(SleepHelperClient.legacySudoersPath)

        let shellCmd = [
            "mkdir -p '/Library/PrivilegedHelperTools' '/Library/LaunchDaemons'",
            "install -o root -g wheel -m 755 \(qSrcHelper) \(qDstHelper)",
            "install -o root -g wheel -m 644 \(qSrcPlist) \(qDstPlist)",
            "rm -f \(qLegacyHelper) \(qLegacySudoers)",
            "/bin/launchctl bootout system/com.vit129.kouen.sleep-helper >/dev/null 2>&1 || true",
            "/bin/launchctl bootstrap system \(qDstPlist)",
            "/bin/launchctl kickstart -k system/com.vit129.kouen.sleep-helper >/dev/null 2>&1 || true",
        ].joined(separator: "; ")

        return "do shell script \"\(escapeForAppleScriptString(shellCmd))\" with administrator privileges"
    }

    public nonisolated static func buildAdminUninstallScript() -> String {
        let qDstHelper = posixSingleQuote(LiveSleepHelperInstallBackend.installedHelperBinaryPath)
        let qDstPlist = posixSingleQuote(LiveSleepHelperInstallBackend.installedDaemonPlistPath)
        let qLegacyHelper = posixSingleQuote(SleepHelperClient.legacyHelperPath)
        let qLegacySudoers = posixSingleQuote(SleepHelperClient.legacySudoersPath)

        let shellCmd = [
            "/usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1 || true",
            "/bin/launchctl bootout system/com.vit129.kouen.sleep-helper >/dev/null 2>&1 || true",
            "rm -f \(qDstPlist) \(qDstHelper) \(qLegacyHelper) \(qLegacySudoers)",
        ].joined(separator: "; ")

        return "do shell script \"\(escapeForAppleScriptString(shellCmd))\" with administrator privileges"
    }

    // MARK: - Approval Polling

    private func startApprovalWatcher() {
        if becomeActiveObserver == nil {
            becomeActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let state = await self.refreshState()
                    if state == .ready {
                        self.stopApprovalWatcher()
                    }
                }
            }
        }
        approvalPollTask?.cancel()
        approvalPollTask = Task { @MainActor [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                let state = await self.refreshState()
                if state != .requiresApproval {
                    self.stopApprovalWatcher()
                    return
                }
            }
        }
    }

    private func stopApprovalWatcher() {
        if let obs = becomeActiveObserver {
            NotificationCenter.default.removeObserver(obs)
            becomeActiveObserver = nil
        }
        approvalPollTask?.cancel()
        approvalPollTask = nil
    }

    private func applyState(_ state: ClosedLidHelperState) {
        let changed = state != lastState
        lastState = state
        if changed {
            onStateChanged?(state)
        }
    }
}
