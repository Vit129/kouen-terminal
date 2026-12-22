import Foundation
import KouenCore
import KouenGit
import KouenIPC
import Observation

/// Observable form state and pure schedule/validation helpers for the New Automation modal sheet.
@MainActor
@Observable
final class NewAutomationSheetModel {
    enum Runner: Int, CaseIterable, Hashable {
        case daemon = 0
        case launchd = 1

        var title: String {
            switch self {
            case .daemon: return "Kouen (daemon)"
            case .launchd: return "macOS launchd"
            }
        }
    }

    struct SchedulePreset: Identifiable, Hashable {
        let id: Int
        let title: String
        let choice: AutomationScheduleDraft.Choice

        func hash(into hasher: inout Hasher) {
            hasher.combine(id)
        }

        static func == (lhs: SchedulePreset, rhs: SchedulePreset) -> Bool {
            lhs.id == rhs.id
        }
    }

    static let schedulePresets: [SchedulePreset] = [
        .init(id: 0, title: "Manual (On-demand only)", choice: .manual),
        .init(id: 1, title: "Every 15 minutes", choice: .interval(15)),
        .init(id: 2, title: "Every 30 minutes", choice: .interval(30)),
        .init(id: 3, title: "Every 1 hour", choice: .interval(60)),
        .init(id: 4, title: "Every 2 hours", choice: .interval(120)),
        .init(id: 5, title: "Every 24 hours", choice: .interval(1440)),
        .init(id: 6, title: "Hourly", choice: .hourly),
        .init(id: 7, title: "Daily", choice: .daily),
        .init(id: 8, title: "Weekdays", choice: .weekdays),
        .init(id: 9, title: "Weekly", choice: .weekly),
        .init(id: 10, title: "Custom cron…", choice: .cron),
    ]

    static let weekdayOptions: [(value: Int, label: String)] = [
        (1, "Monday"), (2, "Tuesday"), (3, "Wednesday"), (4, "Thursday"),
        (5, "Friday"), (6, "Saturday"), (0, "Sunday"),
    ]

    var prompt = ""
    var runner: Runner = .daemon {
        didSet { applyRunnerConstraints() }
    }
    var projects: [AutomationFormChoices.Project] = []
    var selectedProjectPath: String
    var isWorktreeMode = true
    var branches: [String] = []
    var selectedBaseBranch = ""
    var isLoadingBranches = false
    var isProtectedBranch = false

    let agentChoices: [AutomationFormChoices.AgentChoice]
    var selectedAgentID: String {
        didSet { syncAgentCapabilities() }
    }
    var agyCatalog: AgyModelCatalog.Catalog?
    var claudeModels: [[String]]?
    var claudeEfforts: [String]?
    var model = ""
    var effort: String?
    var reuseSession = false

    var schedulePresetID = 0 {
        didSet { prefillCronIfNeeded(previousPresetID: oldValue) }
    }
    var timeText = "09:00"
    var minuteText = "0"
    var weekday = 1
    var cronText = "0 9 * * 1-5"
    var graceIndex = 0
    var precheckCommand = ""
    var timeoutText = "60"

    var isSubmitting = false
    var submitError: String?

    private let fallbackRepoPath: String

    init(
        snapshot: SessionSnapshot,
        activeCwd: String?,
        fallbackRepoPath: String
    ) {
        self.fallbackRepoPath = fallbackRepoPath
        self.agentChoices = NewTabAgentPickerLogic.agentChoices()
        self.selectedAgentID = agentChoices.first?.id ?? AgentKind.claudeCode.rawValue
        self.selectedProjectPath = fallbackRepoPath

        let wt = WorktreeManager()
        let resolved = AutomationFormChoices.projects(
            snapshot: snapshot,
            recents: RecentProjectsStore.load(),
            repoRoot: { wt.repoRoot(for: $0) },
            activeCwd: activeCwd
        )
        self.projects = resolved.items
        if !resolved.items.isEmpty {
            let idx = max(0, min(resolved.defaultIndex, resolved.items.count - 1))
            self.selectedProjectPath = resolved.items[idx].rootPath
        }
        syncAgentCapabilities()
    }

    var isLaunchd: Bool { runner == .launchd }

    var selectedAgent: AutomationFormChoices.AgentChoice {
        agentChoices.first(where: { $0.id == selectedAgentID }) ?? agentChoices[0]
    }

    var selectedProject: AutomationFormChoices.Project? {
        projects.first(where: { $0.rootPath == selectedProjectPath })
    }

    var availableModels: [String] {
        guard let kind = selectedAgent.kind else { return [] }
        return NewTabAgentPickerLogic.models(for: kind, agyCatalog: agyCatalog, claudeModels: claudeModels)
    }

    var availableEfforts: [String] {
        guard let kind = selectedAgent.kind else { return [] }
        return NewTabAgentPickerLogic.efforts(for: kind, agyCatalog: agyCatalog, claudeEfforts: claudeEfforts)
    }

    func loadAgentCatalogs() async {
        async let agy = Task.detached(priority: .userInitiated) { AgyModelCatalog.current() }.value
        async let claude = Task.detached(priority: .utility) { ClaudeModelCatalog.current() }.value
        async let efforts = Task.detached(priority: .utility) { ClaudeModelCatalog.currentEfforts() }.value
        agyCatalog = await agy
        claudeModels = await claude
        claudeEfforts = await efforts
    }

    var supportsModel: Bool {
        selectedAgent.kind.map(AgentLaunchCommands.supportsModel(kind:)) ?? false
    }

    var supportsEffort: Bool {
        selectedAgent.kind.map(AgentLaunchCommands.supportsEffort(kind:)) ?? false
    }

    var sessionReuseAvailability: (available: Bool, reason: String?) {
        AutomationFormChoices.sessionReuseAvailable(
            agent: selectedAgent,
            isWorktree: isWorktreeMode,
            isLaunchd: isLaunchd
        )
    }

    var currentScheduleChoice: AutomationScheduleDraft.Choice {
        Self.schedulePresets.first(where: { $0.id == schedulePresetID })?.choice ?? .manual
    }

    var scheduleDraft: AutomationScheduleDraft {
        AutomationScheduleDraft(
            choice: currentScheduleChoice,
            timeText: timeText,
            minuteText: minuteText,
            weekday: weekday,
            cronText: cronText
        )
    }

    var runnerDescription: String {
        isLaunchd
            ? "Runs in the background even when Kouen is closed (macOS launchd). Headless, logs to ~/Library/Logs/Kouen/jobs; no live pane, no worktree."
            : "Runs while Kouen is open. Opens a session you can watch; supports worktrees, precheck, and Run now."
    }

    var scheduleSummary: (text: String, isError: Bool) {
        switch scheduleDraft.resolve() {
        case .invalid(let msg):
            return (msg, true)
        case .valid(let schedule, _, _) where schedule.kind == .manual:
            return ("Runs only when you click Run now.", false)
        case .valid(let schedule, _, _) where schedule.kind == .interval:
            return ("Runs every \(schedule.intervalMinutes ?? 0) min while Kouen is open.", false)
        case .valid(_, let cron, let next):
            let nextText = next.map {
                DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short)
            } ?? "—"
            return ("Cron: \(cron ?? "") · Next: \(nextText)", false)
        }
    }

    var showGraceRow: Bool {
        currentScheduleChoice != .manual && !isLaunchd
    }

    func loadSidebarProjects(snapshot: SessionSnapshot) async {
        let loaded = await Task.detached(priority: .userInitiated) {
            let catalog = ProjectStore.loadPersistedCatalog()
            let wt = WorktreeManager()
            return NewTabAgentPickerLogic.sessionPanelProjects(
                entries: catalog.projects,
                categories: catalog.categories,
                pendingReconciliationPaths: catalog.pendingReconciliationPaths,
                snapshot: snapshot,
                repoRoot: { wt.repoRoot(for: $0) }
            )
        }.value
        guard !loaded.isEmpty else { return }
        var merged = loaded
        if !selectedProjectPath.isEmpty,
           !merged.contains(where: { ProjectStore.directoryIdentity($0.rootPath) == ProjectStore.directoryIdentity(selectedProjectPath) }) {
            merged.insert(
                AutomationFormChoices.Project(
                    rootPath: selectedProjectPath,
                    displayName: ProjectGroupResolver.projectGroupDisplayName(forRootPath: selectedProjectPath),
                    workspaceID: nil
                ),
                at: 0
            )
        }
        projects = merged
    }

    func reloadProjectGitState() async {
        let repo = selectedProjectPath.isEmpty ? fallbackRepoPath : selectedProjectPath
        isLoadingBranches = true
        let result = await Task.detached(priority: .userInitiated) {
            let branches = AutomationFormChoices.branches(repo: repo)
            let defaultBranch = WorktreeManager().defaultBaseBranch(repoPath: repo)
            let headBranch = SessionCoordinator.readGitHead(at: repo)
            let protected = headBranch.map { WorktreeManager.protectedBranches.contains($0) } ?? false
            return (branches, defaultBranch, protected)
        }.value
        branches = result.0
        if let idx = AutomationFormChoices.defaultBranchSelection(branches: result.0, default: result.1) {
            selectedBaseBranch = result.0[idx]
        } else {
            selectedBaseBranch = ""
        }
        isProtectedBranch = result.2
        isLoadingBranches = false
    }

    static func supportsHeadless(_ kind: AgentKind?) -> Bool {
        guard let kind else { return false }
        return LaunchdJobFiles.headlessCommand(agent: kind, promptFile: "", model: nil, effort: nil) != nil
    }

    func isAgentEnabled(_ choice: AutomationFormChoices.AgentChoice) -> Bool {
        if isLaunchd {
            return Self.supportsHeadless(choice.kind)
        }
        return true
    }

    func validateForSubmit() -> String? {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPrompt.isEmpty {
            return "Prompt cannot be empty."
        }
        if case let .invalid(msg) = scheduleDraft.resolve() {
            return msg
        }
        if isLaunchd {
            if !Self.supportsHeadless(selectedAgent.kind) {
                return "This agent has no headless mode; pick another agent for the launchd runner."
            }
            if case let .valid(schedule, _, _) = scheduleDraft.resolve(),
               case let .failure(error) = LaunchdCalendar.mapping(for: schedule) {
                return error.message
            }
        }
        if supportsModel {
            let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedModel.isEmpty && !AutomationOptions.isValidModel(trimmedModel) {
                return "Model contains invalid characters (allowed: letters, digits, . _ : / -)."
            }
        }
        if !isWorktreeMode && !isLaunchd && isProtectedBranch {
            return "Current folder is on a protected branch. Switch to Worktree so automation can run safely."
        }
        return nil
    }

    func buildFormResult() -> AutomationFormAccessory.FormResult? {
        guard validateForSubmit() == nil else { return nil }
        guard case let .valid(schedule, _, _) = scheduleDraft.resolve() else { return nil }

        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let interval = schedule.kind == .interval ? (schedule.intervalMinutes ?? 0) : 0
        let trimmedPrecheck = precheckCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedTimeout = Int(timeoutText.trimmingCharacters(in: .whitespacesAndNewlines))
        let timeoutVal = parsedTimeout.map { min(max($0, 1), 600) }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelVal = (supportsModel && !trimmedModel.isEmpty) ? trimmedModel : nil
        let effortVal = (supportsEffort && effort?.isEmpty == false) ? effort : nil

        let workspaceMode = (isWorktreeMode && !isLaunchd) ? "worktree" : "current"
        let baseBranch = (isWorktreeMode && !isLaunchd && !selectedBaseBranch.isEmpty) ? selectedBaseBranch : nil
        let graceSeconds: Int? = (currentScheduleChoice == .manual || isLaunchd)
            ? nil
            : AutomationGrace.choices[max(0, min(graceIndex, AutomationGrace.choices.count - 1))].seconds
        let sessionMode = (sessionReuseAvailability.available && reuseSession) ? "reuse" : nil

        let options = AutomationOptions(
            precheckCommand: trimmedPrecheck.isEmpty ? nil : trimmedPrecheck,
            precheckTimeoutSeconds: timeoutVal,
            model: modelVal,
            effort: effortVal,
            workspaceMode: workspaceMode,
            baseBranch: baseBranch,
            graceSeconds: graceSeconds,
            sessionMode: sessionMode
        )

        let repoPath = selectedProject?.rootPath ?? (selectedProjectPath.isEmpty ? fallbackRepoPath : selectedProjectPath)
        return AutomationFormAccessory.FormResult(
            repoPath: repoPath,
            workspaceID: selectedProject?.workspaceID,
            prompt: trimmedPrompt,
            agent: selectedAgent.id,
            intervalMinutes: interval,
            schedule: schedule,
            options: options,
            isLaunchd: isLaunchd,
            agentKind: selectedAgent.kind
        )
    }

    private func applyRunnerConstraints() {
        if isLaunchd {
            isWorktreeMode = false
            reuseSession = false
            let inChoices = agentChoices.contains { $0.id == selectedAgentID }
            if (!inChoices || !isAgentEnabled(selectedAgent)),
               let firstValid = agentChoices.first(where: { isAgentEnabled($0) }) {
                selectedAgentID = firstValid.id
            }
        }
    }

    private func syncAgentCapabilities() {
        if !supportsModel { model = "" }
        if !supportsEffort || (effort.map { !availableEfforts.contains($0) } ?? false) {
            effort = nil
        }
        if !sessionReuseAvailability.available {
            reuseSession = false
        }
    }

    func cronField(at index: Int) -> String {
        let parts = cronText.split(whereSeparator: \.isWhitespace).map(String.init)
        guard index < parts.count else { return "*" }
        return parts[index]
    }

    func setCronField(_ value: String, at index: Int) {
        var parts = cronText.split(whereSeparator: \.isWhitespace).map(String.init)
        while parts.count < 5 { parts.append("*") }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        parts[index] = trimmed.isEmpty ? "*" : trimmed
        cronText = parts.prefix(5).joined(separator: " ")
    }

    private func prefillCronIfNeeded(previousPresetID: Int) {
        guard schedulePresetID == 10, previousPresetID != 10 else { return }
        let prevChoice = Self.schedulePresets.first(where: { $0.id == previousPresetID })?.choice ?? .manual
        let prevDraft = AutomationScheduleDraft(
            choice: prevChoice,
            timeText: timeText,
            minuteText: minuteText,
            weekday: weekday,
            cronText: cronText
        )
        if case .valid(_, let cron, _) = prevDraft.resolve(), let cron, !cron.isEmpty {
            cronText = cron
        } else if cronText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cronText = "0 9 * * 1-5"
        }
    }
}
