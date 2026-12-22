import Foundation
import KouenCore
import KouenIPC
import SwiftUI

/// Persistence for the last-used new-tab agent picker choices (never the prompt).
public enum NewTabAgentPickerDefaults {
    private static let agentKey = "newTabPicker.agent"
    private static let workspaceKey = "newTabPicker.workspace"
    private static func modelKey(for agentID: String) -> String { "newTabPicker.model.\(agentID)" }
    private static func effortKey(for agentID: String) -> String { "newTabPicker.effort.\(agentID)" }

    public static func load(
        agents: [AutomationFormChoices.AgentChoice],
        defaults: UserDefaults = .standard
    ) -> NewTabAgentPickerLogic.Selection {
        let savedAgentID = defaults.string(forKey: agentKey)
        let agent = savedAgentID.flatMap { id in agents.first(where: { $0.id == id }) } ?? agents.first
        let model = agent.flatMap { defaults.string(forKey: modelKey(for: $0.id)) } ?? ""
        let effort = agent.flatMap { defaults.string(forKey: effortKey(for: $0.id)) }
        let useWorktree = defaults.bool(forKey: workspaceKey)
        return NewTabAgentPickerLogic.Selection(
            agent: agent,
            model: model,
            effort: effort,
            prompt: "",
            useWorktree: useWorktree,
            baseBranch: nil
        )
    }

    public static func save(
        _ selection: NewTabAgentPickerLogic.Selection,
        defaults: UserDefaults = .standard
    ) {
        if let agent = selection.agent {
            defaults.set(agent.id, forKey: agentKey)
            let trimmedModel = selection.model.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedModel.isEmpty {
                defaults.removeObject(forKey: modelKey(for: agent.id))
            } else {
                defaults.set(trimmedModel, forKey: modelKey(for: agent.id))
            }
            if let effort = selection.effort, !effort.isEmpty {
                defaults.set(effort, forKey: effortKey(for: agent.id))
            } else {
                defaults.removeObject(forKey: effortKey(for: agent.id))
            }
        } else {
            defaults.removeObject(forKey: agentKey)
        }
        defaults.set(selection.useWorktree, forKey: workspaceKey)
    }
}

/// SwiftUI popover content for launching a new tab with an optional agent, model, effort, prompt, and worktree.
struct NewTabAgentPickerView: View {
    let agents: [AutomationFormChoices.AgentChoice]
    @SwiftUI.Binding var selection: NewTabAgentPickerLogic.Selection
    let repoRoot: String?
    let branchesLoader: @Sendable (String) async -> (branches: [String], defaultBranch: String?)
    let defaults: UserDefaults
    let onLaunch: (NewTabAgentPickerLogic.Selection) -> Void
    let onCancel: () -> Void
    let onBrowseComplete: () -> Void

    @State private var projects: [AutomationFormChoices.Project] = []
    @State private var otherProjectIsGitRepo = true
    @State private var agyCatalog: AgyModelCatalog.Catalog?
    @State private var claudeModels: [[String]]?
    @State private var claudeEfforts: [String]?

    init(
        agents: [AutomationFormChoices.AgentChoice] = NewTabAgentPickerLogic.agentChoices(),
        selection: SwiftUI.Binding<NewTabAgentPickerLogic.Selection>,
        repoRoot: String?,
        branchesLoader: @escaping @Sendable (String) async -> (branches: [String], defaultBranch: String?) = { repo in
            await Task.detached(priority: .userInitiated) {
                let list = AutomationFormChoices.branches(repo: repo)
                let def = WorktreeManager().defaultBaseBranch(repoPath: repo)
                return (list, def)
            }.value
        },
        defaults: UserDefaults = .standard,
        onLaunch: @escaping (NewTabAgentPickerLogic.Selection) -> Void,
        onCancel: @escaping () -> Void,
        onBrowseComplete: @escaping () -> Void = {}
    ) {
        self.agents = agents
        self._selection = selection
        self.repoRoot = repoRoot
        self.branchesLoader = branchesLoader
        self.defaults = defaults
        self.onLaunch = onLaunch
        self.onCancel = onCancel
        self.onBrowseComplete = onBrowseComplete
    }

    private var selectedKind: AgentKind? { selection.agent?.kind }
    private var supportsModel: Bool { selectedKind.map(AgentLaunchCommands.supportsModel(kind:)) ?? false }
    private var supportsEffort: Bool { selectedKind.map(AgentLaunchCommands.supportsEffort(kind:)) ?? false }
    private var validationError: String? {
        NewTabAgentPickerLogic.validate(
            selection,
            repoRoot: repoRoot,
            otherProjectIsGitRepo: otherProjectIsGitRepo,
            discoveredEfforts: selectedKind.flatMap {
                NewTabAgentPickerLogic.discoveredEfforts(for: $0, agyCatalog: agyCatalog, claudeEfforts: claudeEfforts)
            }
        )
    }

    /// `agy models` hits the network and `claude` is spawned; keep both off the main thread.
    private func loadCatalogs(force: Bool) async {
        async let agy = Task.detached(priority: .userInitiated) { AgyModelCatalog.current(force: force) }.value
        async let models = Task.detached(priority: .utility) { ClaudeModelCatalog.current(force: force) }.value
        async let efforts = Task.detached(priority: .utility) { ClaudeModelCatalog.currentEfforts(force: force) }.value
        agyCatalog = await agy
        claudeModels = await models
        claudeEfforts = await efforts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Agent Session")
                .font(.headline)

            // Agent
            VStack(alignment: .leading, spacing: 4) {
                Text("Agent").font(.caption).foregroundStyle(.secondary)
                Picker("Agent", selection: Binding(
                    get: { selection.agent?.id ?? "" },
                    set: { newID in
                        let chosen = agents.first(where: { $0.id == newID })
                        selection.agent = chosen
                        if let chosen {
                            selection.model = defaults.string(forKey: "newTabPicker.model.\(chosen.id)") ?? ""
                            selection.effort = defaults.string(forKey: "newTabPicker.effort.\(chosen.id)")
                        } else {
                            selection.model = ""
                            selection.effort = nil
                        }
                    }
                )) {
                    ForEach(agents, id: \.id) { choice in
                        Text(choice.title).tag(choice.id)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("newTabPicker.agent")
            }

            // Model
            if supportsModel, let kind = selectedKind {
                let models = NewTabAgentPickerLogic.models(for: kind, agyCatalog: agyCatalog, claudeModels: claudeModels)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Model").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            Task { await loadCatalogs(force: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help("Refresh models and effort levels")
                        .accessibilityLabel("Refresh models")
                        .accessibilityIdentifier("newTabPicker.refreshModels")
                    }
                    Picker("Model", selection: $selection.model) {
                        Text("Default").tag("")
                        ForEach(models, id: \.self) { m in
                            Text(NewTabAgentPickerLogic.modelLabel(m, agyCatalog: agyCatalog, claudeModels: claudeModels)).tag(m)
                        }
                        // A saved model that is no longer listed stays selectable instead of blanking the picker.
                        if !selection.model.isEmpty, !models.contains(selection.model) {
                            Text(selection.model).tag(selection.model)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("newTabPicker.model")
                }
            }

            // Effort
            if supportsEffort, let kind = selectedKind {
                let efforts = NewTabAgentPickerLogic.efforts(for: kind, agyCatalog: agyCatalog, claudeEfforts: claudeEfforts)
                if !efforts.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Effort").font(.caption).foregroundStyle(.secondary)
                        Picker("Effort", selection: Binding(
                            get: { selection.effort ?? "" },
                            set: { selection.effort = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("Default").tag("")
                            ForEach(efforts, id: \.self) { e in
                                Text(AutomationFormChoices.effortLabel(e)).tag(e)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityIdentifier("newTabPicker.effort")
                    }
                }
            }

            // Prompt
            if selectedKind != nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Prompt (optional)").font(.caption).foregroundStyle(.secondary)
                    TextField("Task or initial prompt...", text: $selection.prompt, axis: .vertical)
                        .lineLimit(2...5)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("newTabPicker.prompt")
                }
            }

            NewTabAgentPickerWhereSection(
                selection: $selection,
                repoRoot: repoRoot,
                projects: projects,
                branchesLoader: branchesLoader,
                otherProjectIsGitRepo: otherProjectIsGitRepo,
                onBrowseComplete: onBrowseComplete
            )

            if let error = validationError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Launch") {
                    NewTabAgentPickerDefaults.save(selection, defaults: defaults)
                    onLaunch(selection)
                }
                .buttonStyle(.borderedProminent)
                .disabled(validationError != nil)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("newTabPicker.launch")
            }
        }
        .padding(14)
        .frame(width: 380)
        .task { await loadCatalogs(force: false) }
        .task(id: selection.projectPath) {
            guard let path = selection.projectPath, !path.isEmpty else {
                otherProjectIsGitRepo = true
                return
            }
            let isRepo = await Task.detached(priority: .userInitiated) {
                WorktreeManager().repoRoot(for: path) != nil
            }.value
            guard !Task.isCancelled else { return }
            otherProjectIsGitRepo = isRepo
            if !isRepo, selection.useWorktree {
                selection.useWorktree = false
                selection.baseBranch = nil
            }
        }
        .task {
            let snapshot = SessionCoordinator.shared.snapshot
            projects = await Task.detached(priority: .userInitiated) {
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
        }
    }
}
