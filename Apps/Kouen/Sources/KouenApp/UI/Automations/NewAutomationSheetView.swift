import KouenCore
import KouenIPC
import SwiftUI

/// Spacious 2-column modal sheet for creating a scheduled job (Kouen daemon cron or macOS launchd).
struct NewAutomationSheetView: View {
    @Bindable var model: NewAutomationSheetModel
    let snapshot: SessionSnapshot
    let onSubmit: (AutomationFormAccessory.FormResult) async -> String?
    let onCancel: () -> Void

    @FocusState private var isPromptFocused: Bool
    @State private var activeInfoPopover: InfoTopic?

    private enum InfoTopic: String, Identifiable {
        case workspace, session, grace
        var id: String { rawValue }

        var message: String {
            switch self {
            case .workspace:
                return "Worktree creates an isolated branch checkout from the selected base branch. Current folder runs directly in the project directory."
            case .session:
                return "Fresh opens a new session each run. Reuse sends future runs to the previous live automation session, or starts a fresh one if it's closed."
            case .grace:
                return "If Kouen wasn't running at the scheduled time, it runs one missed occurrence when available within this window. Older missed runs are skipped."
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            HStack(alignment: .top, spacing: 0) {
                leftPromptPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                rightConfigPane
                    .frame(width: 310)
            }

            Divider()
            footerBar
        }
        .frame(width: 760, height: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            isPromptFocused = true
        }
        .task {
            await model.loadSidebarProjects(snapshot: snapshot)
        }
        .task {
            await model.loadAgentCatalogs()
        }
        .task(id: model.selectedProjectPath) {
            await model.reloadProjectGitState()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack {
            Text("Create automation")
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            Button {
                onCancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Close")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    // MARK: - Left Column (Prompt)

    private var leftPromptPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("PROMPT")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                    )

                if model.prompt.isEmpty {
                    Text("Run the weekly dependency audit and summarize risky changes.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                }

                TextEditor(text: $model.prompt)
                    .font(.system(size: 12.5))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .focused($isPromptFocused)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Text("Supports skills, file paths, and built-in commands like /goal.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(16)
    }

    // MARK: - Right Column (Config)

    private var rightConfigPane: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                // AGENT
                section(label: "AGENT") {
                    Picker("Agent", selection: $model.selectedAgentID) {
                        ForEach(model.agentChoices, id: \.id) { choice in
                            let enabled = model.isAgentEnabled(choice)
                            Text(enabled ? choice.title : "\(choice.title) (no headless mode)")
                                .tag(choice.id)
                        }
                    }
                    .labelsHidden()

                    if model.supportsModel {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Model (optional)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            Picker("Model", selection: $model.model) {
                                Text("Default").tag("")
                                ForEach(model.availableModels, id: \.self) { m in
                                    Text(NewTabAgentPickerLogic.modelLabel(m, agyCatalog: model.agyCatalog, claudeModels: model.claudeModels)).tag(m)
                                }
                            }
                            .labelsHidden()
                        }
                    }

                    if model.supportsEffort, !model.availableEfforts.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Effort")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            Picker("Effort", selection: Binding(
                                get: { model.effort ?? "" },
                                set: { model.effort = $0.isEmpty ? nil : $0 }
                            )) {
                                Text("Default").tag("")
                                ForEach(model.availableEfforts, id: \.self) { e in
                                    Text(AutomationFormChoices.effortLabel(e)).tag(e)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        }
                    }
                }

                // RUNNER (Kouen daemon vs macOS launchd)
                section(label: "RUNNER") {
                    Picker("Runner", selection: $model.runner) {
                        ForEach(NewAutomationSheetModel.Runner.allCases, id: \.self) { r in
                            Text(r.title).tag(r)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Text(model.runnerDescription)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // PROJECT
                section(label: "PROJECT") {
                    Picker("Project", selection: $model.selectedProjectPath) {
                        ForEach(model.projects, id: \.rootPath) { p in
                            Text(p.displayName).tag(p.rootPath)
                        }
                    }
                    .labelsHidden()
                }

                // WORKSPACE
                section(label: "WORKSPACE", info: .workspace) {
                    Picker("Workspace", selection: $model.isWorktreeMode) {
                        Text("Worktree").tag(true)
                        Text("Current folder").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(model.isLaunchd)

                    if model.isWorktreeMode && !model.isLaunchd {
                        HStack(spacing: 6) {
                            Picker("Base branch", selection: $model.selectedBaseBranch) {
                                if model.branches.isEmpty {
                                    Text("Repository default").tag("")
                                } else {
                                    ForEach(model.branches, id: \.self) { b in
                                        Text(b).tag(b)
                                    }
                                }
                            }
                            .labelsHidden()
                            if model.isLoadingBranches {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }

                    if !model.isWorktreeMode && !model.isLaunchd && model.isProtectedBranch {
                        Text("Current folder is on a protected branch. Switch to Worktree so automation can run safely.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // SESSION
                section(label: "SESSION", info: .session) {
                    let avail = model.sessionReuseAvailability
                    Picker("Session", selection: $model.reuseSession) {
                        Text("Fresh").tag(false)
                        Text("Reuse").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(!avail.available)

                    if let reason = avail.reason {
                        Text(reason)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // SCHEDULE
                section(label: "SCHEDULE") {
                    Picker("Schedule", selection: $model.schedulePresetID) {
                        ForEach(NewAutomationSheetModel.schedulePresets) { preset in
                            Text(preset.title).tag(preset.id)
                        }
                    }
                    .labelsHidden()

                    scheduleDetailControls

                    let summary = model.scheduleSummary
                    Text(summary.text)
                        .font(.system(size: 10.5))
                        .foregroundStyle(summary.isError ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // GRACE
                if model.showGraceRow {
                    section(label: "GRACE", info: .grace) {
                        Picker("Grace", selection: $model.graceIndex) {
                            ForEach(Array(AutomationGrace.choices.enumerated()), id: \.offset) { idx, c in
                                Text(c.label).tag(idx)
                            }
                        }
                        .labelsHidden()
                    }
                }

                // PRECHECK & TIMEOUT
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("PRECHECK")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("TIMEOUT (s)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        TextField("60", text: $model.timeoutText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(width: 52)
                    }
                    TextField("Optional shell command (non-zero skips run)", text: $model.precheckCommand)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                }
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private var scheduleDetailControls: some View {
        switch model.currentScheduleChoice {
        case .hourly:
            HStack {
                Text("Minute (0–59)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                TextField("0", text: $model.minuteText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 64)
            }
        case .daily, .weekdays:
            HStack {
                Text("Time (HH:mm)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                TextField("09:00", text: $model.timeText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
            }
        case .weekly:
            HStack {
                Picker("Day", selection: $model.weekday) {
                    ForEach(NewAutomationSheetModel.weekdayOptions, id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }
                .labelsHidden()
                TextField("09:00", text: $model.timeText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 72)
            }
        case .cron:
            VStack(alignment: .leading, spacing: 6) {
                TextField("0 9 * * 1-5", text: $model.cronText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))

                HStack(spacing: 4) {
                    cronFieldBox(title: "Min", index: 0)
                    cronFieldBox(title: "Hour", index: 1)
                    cronFieldBox(title: "Day", index: 2)
                    cronFieldBox(title: "Mon", index: 3)
                    cronFieldBox(title: "Wkday", index: 4)
                }
            }
        case .manual, .interval:
            EmptyView()
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            if let error = model.submitError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else {
                Text("Once saved, runs automatically until paused.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Cancel") {
                onCancel()
            }
            .keyboardShortcut(.cancelAction)

            Button {
                submit()
            } label: {
                if model.isSubmitting {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Create")
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(model.isSubmitting)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func submit() {
        if let err = model.validateForSubmit() {
            model.submitError = err
            return
        }
        guard let result = model.buildFormResult() else { return }
        model.submitError = nil
        model.isSubmitting = true
        Task { @MainActor in
            let err = await onSubmit(result)
            model.isSubmitting = false
            if let err {
                model.submitError = err
            }
        }
    }

    private func cronFieldBox(title: String, index: Int) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
            TextField("*", text: Binding(
                get: { model.cronField(at: index) },
                set: { model.setCronField($0, at: index) }
            ))
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.center)
            .font(.system(size: 11, design: .monospaced))
        }
        .frame(maxWidth: .infinity)
    }

    private func section<Content: View>(
        label: String,
        info: InfoTopic? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(label)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                if let info {
                    Button {
                        activeInfoPopover = (activeInfoPopover == info) ? nil : info
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: Binding(
                        get: { activeInfoPopover == info },
                        set: { if !$0 && activeInfoPopover == info { activeInfoPopover = nil } }
                    ), arrowEdge: .top) {
                        Text(info.message)
                            .font(.system(size: 11.5))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 240)
                            .padding(10)
                    }
                }
            }
            content()
        }
    }
}
