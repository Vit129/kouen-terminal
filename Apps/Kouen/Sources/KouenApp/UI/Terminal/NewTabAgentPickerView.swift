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
    let repoRoot: String?
    let branchesLoader: @Sendable (String) async -> (branches: [String], defaultBranch: String?)
    let defaults: UserDefaults
    let onLaunch: (NewTabAgentPickerLogic.Selection) -> Void
    let onCancel: () -> Void

    @State private var selection: NewTabAgentPickerLogic.Selection
    @State private var branches: [String] = []
    @State private var isLoadingBranches = false
    @State private var agyCatalog: AgyModelCatalog.Catalog?

    init(
        agents: [AutomationFormChoices.AgentChoice] = NewTabAgentPickerLogic.agentChoices(),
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
        onCancel: @escaping () -> Void
    ) {
        self.agents = agents
        self.repoRoot = repoRoot
        self.branchesLoader = branchesLoader
        self.defaults = defaults
        self.onLaunch = onLaunch
        self.onCancel = onCancel
        _selection = State(initialValue: NewTabAgentPickerDefaults.load(agents: agents, defaults: defaults))
    }

    private var selectedKind: AgentKind? { selection.agent?.kind }
    private var supportsModel: Bool { selectedKind.map(AgentLaunchCommands.supportsModel(kind:)) ?? false }
    private var supportsEffort: Bool { selectedKind.map(AgentLaunchCommands.supportsEffort(kind:)) ?? false }
    private var validationError: String? { NewTabAgentPickerLogic.validate(selection, repoRoot: repoRoot) }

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
                let models = NewTabAgentPickerLogic.models(for: kind, agyCatalog: agyCatalog)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Model").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("Default", text: $selection.model)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("newTabPicker.model")
                        if !models.isEmpty {
                            Menu {
                                Button("Default") { selection.model = "" }
                                Divider()
                                ForEach(models, id: \.self) { m in
                                    Button(NewTabAgentPickerLogic.modelLabel(m, agyCatalog: agyCatalog)) { selection.model = m }
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                        }
                    }
                }
            }

            // Effort
            if supportsEffort, let kind = selectedKind {
                let efforts = kind == .antigravity && agyCatalog != nil
                    ? agyCatalog!.efforts.filter(AutomationOptions.allowedEfforts.contains)
                    : AutomationFormChoices.efforts(for: kind)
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

            // Where
            VStack(alignment: .leading, spacing: 4) {
                Text("Where").font(.caption).foregroundStyle(.secondary)
                Picker("Where", selection: $selection.useWorktree) {
                    Text("This folder").tag(false)
                    Text("New worktree").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(repoRoot == nil)
                .accessibilityIdentifier("newTabPicker.workspace")
                if repoRoot == nil {
                    Text("Worktree requires a git repository")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            // Base branch (worktree only)
            if selection.useWorktree, let repo = repoRoot {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Base branch").font(.caption).foregroundStyle(.secondary)
                        if isLoadingBranches {
                            ProgressView().controlSize(.small)
                        }
                    }
                    Picker("Base branch", selection: Binding(
                        get: { selection.baseBranch ?? "" },
                        set: { selection.baseBranch = $0.isEmpty ? nil : $0 }
                    )) {
                        Text("Repository default").tag("")
                        ForEach(branches, id: \.self) { b in
                            Text(b).tag(b)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("newTabPicker.branch")
                }
                .task(id: repo) {
                    guard branches.isEmpty else { return }
                    isLoadingBranches = true
                    let loaded = await branchesLoader(repo)
                    branches = loaded.branches
                    if selection.baseBranch == nil,
                       let idx = AutomationFormChoices.defaultBranchSelection(
                           branches: loaded.branches,
                           default: loaded.defaultBranch
                       ) {
                        selection.baseBranch = loaded.branches[idx]
                    }
                    isLoadingBranches = false
                }
            }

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
        .task {
            // `agy models` hits the network; keep it off the main thread.
            agyCatalog = await Task.detached(priority: .userInitiated) { AgyModelCatalog.current() }.value
        }
    }
}
