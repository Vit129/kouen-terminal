import AppKit
import Foundation
import KouenCore
import KouenIPC

@MainActor
final class AutomationFormAccessory: NSStackView, NSTextFieldDelegate, NSComboBoxDelegate {
    struct FormResult {
        let repoPath: String
        let workspaceID: UUID?
        let prompt: String
        let agent: String
        let intervalMinutes: Int
        let schedule: AutomationSchedule
        let options: AutomationOptions
        /// True when the job runs through macOS launchd instead of the Kouen daemon.
        let isLaunchd: Bool
        let agentKind: AgentKind?
    }

    private static let repeatTitles = [
        "Manual (On-demand only)",
        "Every 15 minutes",
        "Every 30 minutes",
        "Every 1 hour",
        "Every 2 hours",
        "Every 24 hours",
        "Hourly",
        "Daily",
        "Weekdays",
        "Weekly",
        "Custom cron..."
    ]

    private let projects: [AutomationFormChoices.Project]
    private let agentChoices: [AutomationFormChoices.AgentChoice]
    private let fallbackRepoPath: String

    private let runnerSegmented = NSSegmentedControl(labels: ["Kouen (daemon)", "macOS launchd"], trackingMode: .selectOne, target: nil, action: nil)
    private let runnerDescription = NSTextField(wrappingLabelWithString: "")
    let promptInput = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 22))
    private let projectPopup = NSPopUpButton()
    private let workspaceSegmented = NSSegmentedControl(labels: ["Worktree", "Current folder"], trackingMode: .selectOne, target: nil, action: nil)
    private let branchRow = NSStackView()
    private let branchPopup = NSPopUpButton()
    private let protectedWarningLabel = NSTextField(labelWithString: "This branch is protected: automation prompts are refused here. Use Worktree.")

    private let agentPopup = NSPopUpButton()
    private let sessionRow = NSStackView()
    private let sessionSegmented = NSSegmentedControl(labels: ["Fresh", "Reuse"], trackingMode: .selectOne, target: nil, action: nil)
    private let sessionReasonLabel = NSTextField(labelWithString: "")
    private let modelRow = NSStackView()
    private let modelCombo = NSComboBox(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
    private let effortRow = NSStackView()
    private var effortSegmented = NSSegmentedControl(labels: ["Default"], trackingMode: .selectOne, target: nil, action: nil)
    private var currentEffortLevels: [String] = []

    private let repeatPopup = NSPopUpButton()

    private let timeRow = NSStackView()
    private let timeField = NSTextField(frame: NSRect(x: 0, y: 0, width: 90, height: 22))

    private let minuteRow = NSStackView()
    private let minuteField = NSTextField(frame: NSRect(x: 0, y: 0, width: 70, height: 22))

    private let weekdayRow = NSStackView()
    private let weekdayPopup = NSPopUpButton()

    private let cronRow = NSStackView()
    private let cronField = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 22))

    private let previewLabel = NSTextField(labelWithString: "")
    private var graceRow = NSStackView()
    private let gracePopup = NSPopUpButton()

    private let precheckField = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 22))
    private let timeoutField = NSTextField(frame: NSRect(x: 0, y: 0, width: 60, height: 22))

    private weak var createButton: NSButton?
    private var draft = AutomationScheduleDraft()

    private var loadedBranches: [String] = []
    private var isLoadingBranches = false
    private var isProtectedBranch = false
    private var branchLoadGeneration = 0

    init(
        createButton: NSButton?,
        snapshot: SessionSnapshot,
        recents: [String] = RecentProjectsStore.load(),
        activeCwd: String?,
        fallbackRepoPath: String
    ) {
        self.createButton = createButton
        self.fallbackRepoPath = fallbackRepoPath
        let wtManager = WorktreeManager()
        let resolved = AutomationFormChoices.projects(
            snapshot: snapshot,
            recents: recents,
            repoRoot: { wtManager.repoRoot(for: $0) },
            activeCwd: activeCwd
        )
        self.projects = resolved.items
        self.agentChoices = AutomationFormChoices.agents()
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 420))
        setupUI(defaultProjectIndex: resolved.defaultIndex)
        rebuildAgentOptions()
        applyRunner()
        reloadProjectGitState()
        refreshState()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var selectedProject: AutomationFormChoices.Project? {
        guard !projects.isEmpty else { return nil }
        let idx = max(0, min(projectPopup.indexOfSelectedItem, projects.count - 1))
        return projects[idx]
    }

    private var selectedAgent: AutomationFormChoices.AgentChoice {
        let idx = max(0, min(agentPopup.indexOfSelectedItem, agentChoices.count - 1))
        return agentChoices[idx]
    }

    var isLaunchd: Bool { runnerSegmented.selectedSegment == 1 }

    private static func supportsHeadless(_ kind: AgentKind?) -> Bool {
        guard let kind else { return false }
        return LaunchdJobFiles.headlessCommand(agent: kind, promptFile: "", model: nil, effort: nil) != nil
    }

    private var isWorktreeMode: Bool {
        workspaceSegmented.selectedSegment == 0
    }

    var result: FormResult? {
        let prompt = promptInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return nil }
        guard case let .valid(schedule, _, _) = draft.resolve() else { return nil }
        if isWorktreeMode && !isLaunchd && isLoadingBranches { return nil }

        let chosenAgent = selectedAgent
        let interval = schedule.kind == .interval ? (schedule.intervalMinutes ?? 0) : 0
        let precheck = precheckField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeoutVal = Int(timeoutField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))

        let modelVal: String?
        if chosenAgent.kind != nil, !modelRow.isHidden {
            let trimmed = modelCombo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            modelVal = trimmed.isEmpty ? nil : trimmed
        } else {
            modelVal = nil
        }

        let effortVal: String?
        if chosenAgent.kind != nil, !effortRow.isHidden {
            let seg = effortSegmented.selectedSegment
            effortVal = (seg > 0 && seg - 1 < currentEffortLevels.count) ? currentEffortLevels[seg - 1] : nil
        } else {
            effortVal = nil
        }

        let workspaceMode = isWorktreeMode && !isLaunchd ? "worktree" : "current"
        let baseBranch: String?
        if isWorktreeMode, !isLaunchd, !loadedBranches.isEmpty {
            let idx = max(0, min(branchPopup.indexOfSelectedItem, loadedBranches.count - 1))
            baseBranch = loadedBranches[idx]
        } else {
            baseBranch = nil
        }

        let graceSeconds: Int?
        if draft.choice == .manual || isLaunchd {
            graceSeconds = nil
        } else {
            let idx = max(0, min(gracePopup.indexOfSelectedItem, AutomationGrace.choices.count - 1))
            graceSeconds = AutomationGrace.choices[idx].seconds
        }

        let availability = AutomationFormChoices.sessionReuseAvailable(agent: chosenAgent, isWorktree: isWorktreeMode, isLaunchd: isLaunchd)
        let sessionMode = (availability.available && sessionSegmented.selectedSegment == 1) ? "reuse" : nil

        let options = AutomationOptions(
            precheckCommand: precheck.isEmpty ? nil : precheck,
            precheckTimeoutSeconds: timeoutVal,
            model: modelVal,
            effort: effortVal,
            workspaceMode: workspaceMode,
            baseBranch: baseBranch,
            graceSeconds: graceSeconds,
            sessionMode: sessionMode
        )
        let project = selectedProject
        return FormResult(
            repoPath: project?.rootPath ?? fallbackRepoPath,
            workspaceID: project?.workspaceID,
            prompt: prompt,
            agent: chosenAgent.id,
            intervalMinutes: interval,
            schedule: schedule,
            options: options,
            isLaunchd: isLaunchd,
            agentKind: chosenAgent.kind
        )
    }

    func validateForSubmit() -> String? {
        let prompt = promptInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if prompt.isEmpty {
            return "Prompt cannot be empty."
        }
        if case let .invalid(msg) = draft.resolve() {
            return msg
        }
        if isLaunchd {
            if !Self.supportsHeadless(selectedAgent.kind) { return "This agent has no headless mode; pick another agent for the launchd runner." }
            if case let .valid(schedule, _, _) = draft.resolve(),
               case let .failure(error) = LaunchdCalendar.mapping(for: schedule) {
                return error.message
            }
        }
        if !modelRow.isHidden {
            let modelVal = modelCombo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !modelVal.isEmpty && !AutomationOptions.isValidModel(modelVal) {
                return "Model contains invalid characters (allowed: letters, digits, . _ : / -)."
            }
        }
        return nil
    }

    private func setupUI(defaultProjectIndex: Int) {
        orientation = .vertical
        alignment = .leading
        spacing = 8

        runnerSegmented.selectedSegment = 0
        runnerSegmented.target = self
        runnerSegmented.action = #selector(runnerChanged)
        runnerDescription.font = .systemFont(ofSize: 10)
        runnerDescription.textColor = .secondaryLabelColor
        runnerDescription.preferredMaxLayoutWidth = 360
        addArrangedSubview(labeledRow("Runner:", control: runnerSegmented))
        addArrangedSubview(runnerDescription)

        let promptLabel = NSTextField(labelWithString: "Task / Prompt:")
        promptLabel.font = .systemFont(ofSize: 11, weight: .medium)
        promptInput.placeholderString = "e.g. Run test suite & report failures"
        promptInput.delegate = self
        addArrangedSubview(promptLabel)
        addArrangedSubview(promptInput)

        // Project picker
        if projects.isEmpty {
            projectPopup.addItem(withTitle: ProjectGroupResolver.projectGroupDisplayName(forRootPath: fallbackRepoPath))
            projectPopup.toolTip = fallbackRepoPath
            projectPopup.isEnabled = false
        } else {
            for (idx, proj) in projects.enumerated() {
                projectPopup.addItem(withTitle: proj.displayName)
                projectPopup.item(at: idx)?.toolTip = proj.rootPath
            }
            projectPopup.selectItem(at: max(0, min(defaultProjectIndex, projects.count - 1)))
        }
        projectPopup.target = self
        projectPopup.action = #selector(projectChanged)
        addArrangedSubview(labeledRow("Project:", control: projectPopup))

        // Workspace segmented control
        workspaceSegmented.selectedSegment = 0
        workspaceSegmented.target = self
        workspaceSegmented.action = #selector(workspaceModeChanged)
        addArrangedSubview(labeledRow("Workspace:", control: workspaceSegmented))

        // Base branch row (Worktree)
        branchRow.orientation = .horizontal
        branchRow.spacing = 8
        let branchLabel = NSTextField(labelWithString: "Base branch:")
        branchLabel.font = .systemFont(ofSize: 11, weight: .medium)
        branchPopup.addItem(withTitle: "Loading branches...")
        branchPopup.isEnabled = false
        branchRow.addArrangedSubview(branchLabel)
        branchRow.addArrangedSubview(branchPopup)
        addArrangedSubview(branchRow)

        // Protected branch warning (Current folder)
        protectedWarningLabel.font = .systemFont(ofSize: 10.5)
        protectedWarningLabel.textColor = .systemOrange
        protectedWarningLabel.lineBreakMode = .byWordWrapping
        protectedWarningLabel.preferredMaxLayoutWidth = 360
        protectedWarningLabel.isHidden = true
        addArrangedSubview(protectedWarningLabel)

        // Agent picker
        agentPopup.addItems(withTitles: agentChoices.map(\.title))
        agentPopup.target = self
        agentPopup.action = #selector(agentChanged)
        addArrangedSubview(labeledRow("AI Agent:", control: agentPopup))

        // Session mode (Fresh vs Reuse)
        sessionRow.orientation = .vertical
        sessionRow.alignment = .leading
        sessionRow.spacing = 2
        sessionSegmented.selectedSegment = 0
        sessionRow.addArrangedSubview(labeledRow("Session:", control: sessionSegmented))
        sessionReasonLabel.font = .systemFont(ofSize: 10.5)
        sessionReasonLabel.textColor = .secondaryLabelColor
        sessionReasonLabel.isHidden = true
        sessionRow.addArrangedSubview(sessionReasonLabel)
        addArrangedSubview(sessionRow)

        // Model combo (editable)
        modelRow.orientation = .horizontal
        modelRow.spacing = 8
        let modelLabel = NSTextField(labelWithString: "Model:")
        modelLabel.font = .systemFont(ofSize: 11, weight: .medium)
        modelCombo.isEditable = true
        modelCombo.completes = true
        modelCombo.placeholderString = "Default"
        modelCombo.delegate = self
        modelRow.addArrangedSubview(modelLabel)
        modelRow.addArrangedSubview(modelCombo)
        addArrangedSubview(modelRow)

        // Effort segmented control
        effortRow.orientation = .horizontal
        effortRow.spacing = 8
        let effortLabel = NSTextField(labelWithString: "Effort:")
        effortLabel.font = .systemFont(ofSize: 11, weight: .medium)
        effortRow.addArrangedSubview(effortLabel)
        effortRow.addArrangedSubview(effortSegmented)
        addArrangedSubview(effortRow)

        // Repeat popup
        repeatPopup.addItems(withTitles: Self.repeatTitles)
        repeatPopup.target = self
        repeatPopup.action = #selector(repeatChanged)
        addArrangedSubview(labeledRow("Repeat:", control: repeatPopup))

        // Conditional: Time (Daily/Weekdays/Weekly)
        timeRow.orientation = .horizontal
        timeRow.spacing = 8
        let timeLabel = NSTextField(labelWithString: "Time (24h HH:mm):")
        timeLabel.font = .systemFont(ofSize: 11, weight: .medium)
        timeField.placeholderString = "09:00"
        timeField.stringValue = draft.timeText
        timeField.delegate = self
        timeRow.addArrangedSubview(timeLabel)
        timeRow.addArrangedSubview(timeField)
        addArrangedSubview(timeRow)

        // Conditional: Minute (Hourly)
        minuteRow.orientation = .horizontal
        minuteRow.spacing = 8
        let minLabel = NSTextField(labelWithString: "At minute (0-59):")
        minLabel.font = .systemFont(ofSize: 11, weight: .medium)
        minuteField.placeholderString = "0"
        minuteField.stringValue = draft.minuteText
        minuteField.delegate = self
        minuteRow.addArrangedSubview(minLabel)
        minuteRow.addArrangedSubview(minuteField)
        addArrangedSubview(minuteRow)

        // Conditional: Weekday (Weekly)
        weekdayRow.orientation = .horizontal
        weekdayRow.spacing = 8
        let wdLabel = NSTextField(labelWithString: "Weekday:")
        wdLabel.font = .systemFont(ofSize: 11, weight: .medium)
        weekdayPopup.addItems(withTitles: ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"])
        weekdayPopup.selectItem(at: draft.weekday)
        weekdayPopup.target = self
        weekdayPopup.action = #selector(weekdayChanged)
        weekdayRow.addArrangedSubview(wdLabel)
        weekdayRow.addArrangedSubview(weekdayPopup)
        addArrangedSubview(weekdayRow)

        // Conditional: Custom cron
        cronRow.orientation = .vertical
        cronRow.alignment = .leading
        cronRow.spacing = 2
        let cronInputRow = NSStackView()
        cronInputRow.orientation = .horizontal
        cronInputRow.spacing = 8
        let cronLabel = NSTextField(labelWithString: "Cron:")
        cronLabel.font = .systemFont(ofSize: 11, weight: .medium)
        cronField.placeholderString = "*/30 * * * *"
        cronField.toolTip = "Examples:\n0 9 * * 1-5 (weekdays 09:00)\n*/15 * * * * (every 15 min)\n0 0 1 * * (monthly)"
        cronField.delegate = self
        cronInputRow.addArrangedSubview(cronLabel)
        cronInputRow.addArrangedSubview(cronField)
        let cronHint = NSTextField(labelWithString: "minute hour day-of-month month day-of-week")
        cronHint.font = .systemFont(ofSize: 10)
        cronHint.textColor = .secondaryLabelColor
        cronRow.addArrangedSubview(cronInputRow)
        cronRow.addArrangedSubview(cronHint)
        addArrangedSubview(cronRow)

        previewLabel.font = .systemFont(ofSize: 11)
        previewLabel.lineBreakMode = .byTruncatingTail
        addArrangedSubview(previewLabel)

        gracePopup.addItems(withTitles: AutomationGrace.choices.map(\.label))
        gracePopup.selectItem(at: 2)
        gracePopup.toolTip = AutomationGrace.tooltip
        graceRow = labeledRow("If missed:", control: gracePopup)
        if let rowLabel = graceRow.arrangedSubviews.first {
            rowLabel.toolTip = AutomationGrace.tooltip
        }
        addArrangedSubview(graceRow)

        // Precheck + timeout
        let precheckLabel = NSTextField(labelWithString: "Precheck command (optional, runs in repo; non-zero exit skips the run):")
        precheckLabel.font = .systemFont(ofSize: 11, weight: .medium)
        precheckField.placeholderString = "e.g. git status --porcelain | grep -q ."
        let timeoutLabel = NSTextField(labelWithString: "Timeout (s):")
        timeoutLabel.font = .systemFont(ofSize: 11)
        let numFmt = NumberFormatter()
        numFmt.allowsFloats = false
        numFmt.minimum = 1
        numFmt.maximum = 600
        timeoutField.formatter = numFmt
        timeoutField.stringValue = "60"
        let precheckH = NSStackView()
        precheckH.orientation = .horizontal
        precheckH.spacing = 6
        precheckH.addArrangedSubview(precheckField)
        precheckH.addArrangedSubview(timeoutLabel)
        precheckH.addArrangedSubview(timeoutField)
        addArrangedSubview(precheckLabel)
        addArrangedSubview(precheckH)
    }

    private func labeledRow(_ title: String, control: NSView) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 11, weight: .medium)
        row.addArrangedSubview(lbl)
        row.addArrangedSubview(control)
        return row
    }

    @objc private func runnerChanged() {
        applyRunner()
        refreshState()
    }

    /// launchd: Current folder only, no Auto-routed agent, agents without a headless command disabled.
    private func applyRunner() {
        let launchd = isLaunchd
        runnerDescription.stringValue = launchd
            ? "Runs in the background even when Kouen is closed (macOS launchd). Headless, logs to ~/Library/Logs/Kouen/jobs; no live pane, no worktree."
            : "Runs while Kouen is running. Opens a session you can watch; supports worktrees, precheck and Run now."
        if launchd { workspaceSegmented.selectedSegment = 1 }
        workspaceSegmented.setEnabled(!launchd, forSegment: 0)

        agentPopup.autoenablesItems = false
        for (idx, choice) in agentChoices.enumerated() {
            guard let item = agentPopup.item(at: idx) else { continue }
            let unsupported = launchd && choice.kind != nil && !Self.supportsHeadless(choice.kind)
            item.title = unsupported ? "\(choice.title) (no headless mode)" : choice.title
            item.isHidden = launchd && choice.kind == nil
            item.isEnabled = !unsupported
        }
        if let current = agentPopup.selectedItem, current.isHidden || !current.isEnabled,
           let firstOK = agentPopup.itemArray.first(where: { !$0.isHidden && $0.isEnabled }) {
            agentPopup.select(firstOK)
        }
        rebuildAgentOptions()
    }

    @objc private func projectChanged() {
        reloadProjectGitState()
        refreshState()
    }

    @objc private func workspaceModeChanged() {
        refreshState()
    }

    @objc private func agentChanged() {
        rebuildAgentOptions()
        refreshState()
    }

    @objc private func repeatChanged() {
        switch repeatPopup.indexOfSelectedItem {
        case 0: draft.choice = .manual
        case 1: draft.choice = .interval(15)
        case 2: draft.choice = .interval(30)
        case 3: draft.choice = .interval(60)
        case 4: draft.choice = .interval(120)
        case 5: draft.choice = .interval(1440)
        case 6: draft.choice = .hourly
        case 7: draft.choice = .daily
        case 8: draft.choice = .weekdays
        case 9: draft.choice = .weekly
        default: draft.choice = .cron
        }
        refreshState()
    }

    @objc private func weekdayChanged() {
        draft.weekday = max(0, min(6, weekdayPopup.indexOfSelectedItem))
        refreshState()
    }

    func controlTextDidChange(_ obj: Notification) {
        draft.timeText = timeField.stringValue
        draft.minuteText = minuteField.stringValue
        draft.cronText = cronField.stringValue
        refreshState()
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        refreshState()
    }

    private func rebuildAgentOptions() {
        let kind = selectedAgent.kind
        let models = AutomationFormChoices.models(for: kind)
        let supportsModel = kind.map { AgentLaunchCommands.supportsModel(kind: $0) } ?? false
        modelRow.isHidden = !supportsModel
        modelCombo.removeAllItems()
        modelCombo.addItems(withObjectValues: models)
        modelCombo.stringValue = ""

        let efforts = AutomationFormChoices.efforts(for: kind)
        currentEffortLevels = efforts
        effortRow.isHidden = efforts.isEmpty
        let labels = ["Default"] + efforts.map(AutomationFormChoices.effortLabel)
        let newSeg = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: nil, action: nil)
        newSeg.selectedSegment = 0
        effortRow.removeArrangedSubview(effortSegmented)
        effortSegmented.removeFromSuperview()
        effortSegmented = newSeg
        effortRow.addArrangedSubview(effortSegmented)
        updateSessionReuseState()
    }

    private func updateSessionReuseState() {
        let agent = selectedAgent
        let supports = agent.kind.map(AgentLaunchCommands.supportsSessionReuse) ?? false
        sessionRow.isHidden = !supports
        let availability = AutomationFormChoices.sessionReuseAvailable(agent: agent, isWorktree: isWorktreeMode, isLaunchd: isLaunchd)
        sessionSegmented.setEnabled(availability.available, forSegment: 1)
        if !availability.available {
            sessionSegmented.selectedSegment = 0
        }
        sessionSegmented.toolTip = availability.reason
        sessionReasonLabel.stringValue = availability.reason ?? ""
        sessionReasonLabel.isHidden = availability.reason == nil
    }

    private func reloadProjectGitState() {
        let repo = selectedProject?.rootPath ?? fallbackRepoPath
        branchLoadGeneration += 1
        let gen = branchLoadGeneration
        isLoadingBranches = true
        loadedBranches = []
        branchPopup.removeAllItems()
        branchPopup.addItem(withTitle: "Loading branches...")
        branchPopup.isEnabled = false
        isProtectedBranch = false

        Task.detached(priority: .userInitiated) { [weak self] in
            let branches = AutomationFormChoices.branches(repo: repo)
            let defaultBranch = WorktreeManager().defaultBaseBranch(repoPath: repo)
            let headBranch = SessionCoordinator.readGitHead(at: repo)
            let protected = headBranch.map { WorktreeManager.protectedBranches.contains($0) } ?? false
            await MainActor.run {
                guard let self, self.branchLoadGeneration == gen else { return }
                self.isLoadingBranches = false
                self.loadedBranches = branches
                self.isProtectedBranch = protected
                self.branchPopup.removeAllItems()
                if branches.isEmpty {
                    self.branchPopup.addItem(withTitle: "(no branches)")
                    self.branchPopup.isEnabled = false
                } else {
                    self.branchPopup.addItems(withTitles: branches)
                    if let idx = AutomationFormChoices.defaultBranchSelection(branches: branches, default: defaultBranch) {
                        self.branchPopup.selectItem(at: idx)
                    }
                    self.branchPopup.isEnabled = true
                }
                self.refreshState()
            }
        }
    }

    private func refreshState() {
        updateSessionReuseState()
        branchRow.isHidden = !isWorktreeMode
        protectedWarningLabel.isHidden = isWorktreeMode || !isProtectedBranch
        graceRow.isHidden = draft.choice == .manual || isLaunchd

        switch draft.choice {
        case .manual, .interval:
            timeRow.isHidden = true
            minuteRow.isHidden = true
            weekdayRow.isHidden = true
            cronRow.isHidden = true
        case .hourly:
            timeRow.isHidden = true
            minuteRow.isHidden = false
            weekdayRow.isHidden = true
            cronRow.isHidden = true
        case .daily, .weekdays:
            timeRow.isHidden = false
            minuteRow.isHidden = true
            weekdayRow.isHidden = true
            cronRow.isHidden = true
        case .weekly:
            timeRow.isHidden = false
            minuteRow.isHidden = true
            weekdayRow.isHidden = false
            cronRow.isHidden = true
        case .cron:
            timeRow.isHidden = true
            minuteRow.isHidden = true
            weekdayRow.isHidden = true
            cronRow.isHidden = false
        }

        let outcome = draft.resolve()
        switch outcome {
        case .valid(let schedule, let cron, let nextRun):
            previewLabel.textColor = .secondaryLabelColor
            var line = AutomationScheduleFormatter.previewLine(choice: draft.choice, cron: cron, nextRun: nextRun)
            var launchdError = false
            if isLaunchd {
                let extra = AutomationScheduleFormatter.launchdLine(schedule)
                launchdError = extra.isError
                line = extra.isError ? extra.text : line + " | " + extra.text
                if extra.isError { previewLabel.textColor = .systemRed }
            }
            previewLabel.stringValue = line
            let promptOk = !promptInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let modelVal = modelCombo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let modelOk = modelRow.isHidden || modelVal.isEmpty || AutomationOptions.isValidModel(modelVal)
            let branchOk = !isWorktreeMode || isLaunchd || !isLoadingBranches
            let agentOk = !isLaunchd || Self.supportsHeadless(selectedAgent.kind)
            createButton?.isEnabled = promptOk && modelOk && branchOk && !launchdError && agentOk
        case .invalid(let msg):
            previewLabel.textColor = .systemRed
            previewLabel.stringValue = msg
            createButton?.isEnabled = false
        }

        layoutSubtreeIfNeeded()
        let size = fittingSize
        frame = NSRect(x: 0, y: 0, width: max(380, size.width), height: size.height)
    }
}
