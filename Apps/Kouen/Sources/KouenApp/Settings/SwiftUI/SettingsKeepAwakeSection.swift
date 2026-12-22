import KouenCore
import KouenIPC
import KouenSettings
import SwiftUI

struct SettingsKeepAwakeSection: View {
    var model: SettingsModel
    var initialStatus: AwakeStatusSnapshot? = nil
    var skipAutoRefresh = false
    var onAwakeSettingsSaved: (@MainActor (AwakeSettings) -> Void)? = nil
    var onAwakeSettingChanged: @MainActor () async -> Void = {
        await AwakeCoordinator.shared.notifySettingsUpdated()
    }
    var onResetSleepDisabled: @MainActor () async -> Void = {
        await AwakeCoordinator.shared.resetStuckSleepDisabled()
    }

    @State private var awakeStatus: AwakeStatusSnapshot
    @State private var helperBusy = false
    @State private var helperFeedback: String?

    init(
        model: SettingsModel,
        initialStatus: AwakeStatusSnapshot? = nil,
        skipAutoRefresh: Bool = false,
        onAwakeSettingsSaved: (@MainActor (AwakeSettings) -> Void)? = nil,
        onAwakeSettingChanged: @escaping @MainActor () async -> Void = {
            await AwakeCoordinator.shared.notifySettingsUpdated()
        },
        onResetSleepDisabled: @escaping @MainActor () async -> Void = {
            await AwakeCoordinator.shared.resetStuckSleepDisabled()
        }
    ) {
        self.model = model
        self.initialStatus = initialStatus
        self.skipAutoRefresh = skipAutoRefresh
        self.onAwakeSettingsSaved = onAwakeSettingsSaved
        self.onAwakeSettingChanged = onAwakeSettingChanged
        self.onResetSleepDisabled = onResetSleepDisabled
        self._awakeStatus = State(initialValue: initialStatus ?? AwakeCoordinator.shared.status)
    }

    private var awake: AwakeSettings { model.settings.awake }

    var body: some View {
        Section("Keep Awake & Closed-Lid") {
            HStack(alignment: .center, spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusHeadline)
                        .accessibilityIdentifier("lbl_sleepHelperStatus_advancedPage")
                    Text(safetySummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                helperActionButton
            }

            if let helperFeedback {
                Text(helperFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if awakeStatus.hasKernelDrift || awakeStatus.kernelSleepDisabled == true {
                HStack {
                    Label(
                        awakeStatus.hasKernelDrift
                            ? "Kernel SleepDisabled is stuck ON without an active lease."
                            : "Kernel SleepDisabled is currently ON.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(awakeStatus.hasKernelDrift ? KouenDesign.Colors.SUI.error : KouenDesign.Colors.SUI.warning)
                    Spacer()
                    Button("Reset SleepDisabled Now") {
                        Task {
                            await onResetSleepDisabled()
                            awakeStatus = AwakeCoordinator.shared.status
                        }
                    }
                    .accessibilityIdentifier("btn_resetSleepDisabled_advancedPage")
                }
            }

            Toggle("Auto-awake during active work", isOn: awakeBinding(\.autoAwakeOnActiveWork))
                .accessibilityIdentifier("chk_autoAwakeActiveWork_advancedPage")
                .help("Keep macOS awake while Kouen agents, subagents, headless runs, builds, or progress bars are running.")

            Toggle("Keep awake with lid closed", isOn: awakeBinding(\.closedLidEnabled))
                .accessibilityIdentifier("chk_closedLidEnabled_advancedPage")
                .help("Uses the KouenSleepHelper LaunchDaemon lease so background runs survive closing the laptop lid.")

            Toggle("Keep idle awake for external AI apps", isOn: awakeBinding(\.keepAwakeForExternalAIApps))
                .accessibilityIdentifier("chk_externalAIIdleAwake_advancedPage")
                .help("Prevents idle sleep while Claude Desktop, Cursor, VS Code, ChatGPT, Codex, Antigravity, Zed, Windsurf, or OpenMausBot are running.")

            Toggle("Allow closed-lid for external AI apps", isOn: awakeBinding(\.closedLidForExternalAIApps))
                .accessibilityIdentifier("chk_externalAIClosedLid_advancedPage")
                .disabled(!awake.keepAwakeForExternalAIApps || !awake.closedLidEnabled)
                .help("Opt in to holding the closed-lid sleep lease for external AI GUI apps (off by default).")

            Toggle("Require AC power for closed-lid", isOn: awakeBinding(\.requireACForClosedLid))
                .accessibilityIdentifier("chk_requireACForClosedLid_advancedPage")
                .disabled(!awake.closedLidEnabled)

            Picker("Minimum battery for closed-lid", selection: awakeBinding(\.minBatteryPercent)) {
                Text("No battery limit").tag(0)
                Text("10%").tag(10)
                Text("20% (Recommended)").tag(20)
                Text("30%").tag(30)
                Text("50%").tag(50)
            }
            .accessibilityIdentifier("pkr_minBatteryPercent_advancedPage")
            .disabled(!awake.closedLidEnabled)

            Picker("Thermal cutoff", selection: awakeBinding(\.thermalCutoff)) {
                Text("Serious (Recommended)").tag(ThermalCutoffLevel.serious)
                Text("Critical Only").tag(ThermalCutoffLevel.critical)
            }
            .accessibilityIdentifier("pkr_thermalCutoff_advancedPage")
            .disabled(!awake.closedLidEnabled)
        }
        .task {
            guard !skipAutoRefresh else { return }
            await AwakeCoordinator.shared.refreshNow()
            awakeStatus = AwakeCoordinator.shared.status
        }
        .onReceive(NotificationCenter.default.publisher(for: NotificationBus.shared.awakeStatusChanged)) { note in
            if let snapshot = note.object as? AwakeStatusSnapshot {
                awakeStatus = snapshot
            } else {
                awakeStatus = AwakeCoordinator.shared.status
            }
        }
    }

    @ViewBuilder
    private var helperActionButton: some View {
        switch awakeStatus.helperState {
        case .ready:
            Button("Uninstall Helper") {
                runHelperAction { await SleepHelperInstaller.shared.uninstall() }
            }
            .disabled(helperBusy)
            .accessibilityIdentifier("btn_uninstallSleepHelper_advancedPage")
        case .requiresApproval:
            Button("Approve in Login Items…") {
                SleepHelperInstaller.shared.openApprovalSettings()
            }
            .accessibilityIdentifier("btn_installSleepHelper_advancedPage")
        case .notInstalled, .legacyHelperPresent, .installedUnreachable:
            Button("Install & Enable Helper") {
                runHelperAction { await SleepHelperInstaller.shared.installOrEnable() }
            }
            .disabled(helperBusy)
            .accessibilityIdentifier("btn_installSleepHelper_advancedPage")
        }
    }

    private func awakeBinding<Value: Equatable>(_ keyPath: WritableKeyPath<AwakeSettings, Value>) -> SwiftUI.Binding<Value> {
        SwiftUI.Binding(
            get: { model.settings.awake[keyPath: keyPath] },
            set: { newValue in
                applyAwakeChange { $0[keyPath: keyPath] = newValue }
            }
        )
    }

    func applyAwakeChange(_ mutate: (inout AwakeSettings) -> Void) {
        var updated = model.settings.awake
        mutate(&updated)
        if let onAwakeSettingsSaved {
            onAwakeSettingsSaved(updated)
        } else {
            model.update(\.awake, updated)
        }
        Task { @MainActor in
            await onAwakeSettingChanged()
        }
    }

    private func runHelperAction(_ work: @escaping @MainActor () async -> SleepHelperInstallActionResult) {
        helperBusy = true
        helperFeedback = nil
        Task { @MainActor in
            let outcome = await work()
            await AwakeCoordinator.shared.refreshNow()
            awakeStatus = AwakeCoordinator.shared.status
            helperBusy = false
            switch outcome {
            case .ready, .installedViaAdminFallback:
                helperFeedback = "Closed-lid helper is active."
            case .requiresApproval:
                helperFeedback = "Approve Kouen in System Settings → Login Items."
            case .cancelled:
                helperFeedback = nil
            case let .failed(msg):
                helperFeedback = msg
            }
        }
    }

    private var statusHeadline: String {
        switch awakeStatus.helperState {
        case .ready:
            return awakeStatus.closedLidLeaseHeld ? "Closed-Lid Helper Active" : "Closed-Lid Helper Ready"
        case .requiresApproval:
            return "Waiting for Login Items Approval"
        case .installedUnreachable:
            return "Helper Installed (Unreachable)"
        case .legacyHelperPresent:
            return "Legacy Helper Detected (Click Install to Upgrade)"
        case .notInstalled:
            return "Closed-Lid Helper Not Installed"
        }
    }

    private var safetySummary: String {
        let power: String = {
            let source = awakeStatus.isOnAC ? "AC" : "Battery"
            if let pct = awakeStatus.batteryPercent {
                return "\(source) \(pct)%"
            }
            return source
        }()
        return "Thermal: \(awakeStatus.thermalStateLabel) · Power: \(power)"
    }

    private var statusDotColor: Color {
        if awakeStatus.hasKernelDrift || awakeStatus.helperState == .installedUnreachable {
            return KouenDesign.Colors.SUI.error
        }
        if awakeStatus.helperState == .requiresApproval || !awakeStatus.pauseReasons.isEmpty {
            return KouenDesign.Colors.SUI.warning
        }
        if awakeStatus.helperState == .ready {
            return KouenDesign.Colors.SUI.success
        }
        return .secondary
    }
}
