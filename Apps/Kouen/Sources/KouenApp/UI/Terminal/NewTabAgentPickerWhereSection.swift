import AppKit
import KouenCore
import KouenGit
import SwiftUI

/// "Where" part of the new-tab agent picker: this worktree, a new worktree, or another project.
struct NewTabAgentPickerWhereSection: View {
    @SwiftUI.Binding var selection: NewTabAgentPickerLogic.Selection
    let repoRoot: String?
    let projects: [AutomationFormChoices.Project]
    let branchesLoader: @Sendable (String) async -> (branches: [String], defaultBranch: String?)

    @State private var branches: [String] = []
    @State private var branchesRepo: String?
    @State private var isLoadingBranches = false
    @State private var currentBranch: String?
    @State private var location: NewTabAgentPickerLogic.Location = .thisWorktree

    private typealias Location = NewTabAgentPickerLogic.Location

    /// Repo the worktree/branch controls act on: the picked project, else the current one.
    private var activeRepo: String? {
        NewTabAgentPickerLogic.target(selection, cwd: "", repoRoot: repoRoot).repoRoot.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Projects other than the current one, plus a browsed folder not in the list yet.
    private var otherProjects: [AutomationFormChoices.Project] {
        var list = projects.filter { $0.rootPath != repoRoot }
        if let path = selection.projectPath, !path.isEmpty, !list.contains(where: { $0.rootPath == path }) {
            list.append(.init(rootPath: path, displayName: (path as NSString).lastPathComponent, workspaceID: nil))
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Where").font(.caption).foregroundStyle(.secondary)
                // Plain @State selection: a computed get/set binding plus a per-segment
                // `.disabled` left the segmented control stuck on its first segment.
                Picker("Where", selection: $location) {
                    Text("This worktree").tag(Location.thisWorktree)
                    Text("New worktree").tag(Location.newWorktree)
                    Text("Other project").tag(Location.otherProject)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("newTabPicker.workspace")
                .onAppear { location = NewTabAgentPickerLogic.location(of: selection) }
                .onChange(of: location) { _, new in
                    if new != NewTabAgentPickerLogic.location(of: selection) { setLocation(new) }
                }

                if location == .thisWorktree, let repo = repoRoot {
                    Label(
                        [currentBranch, (repo as NSString).lastPathComponent].compactMap { $0 }.joined(separator: " · "),
                        systemImage: "arrow.triangle.branch"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                } else if repoRoot == nil, location != .otherProject {
                    Text("Worktree requires a git repository")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if location == .otherProject {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Project").font(.caption).foregroundStyle(.secondary)
                    Picker("Project", selection: Binding(
                        get: { selection.projectPath ?? "" },
                        set: { pickProject($0) }
                    )) {
                        Text("Choose…").tag("")
                        ForEach(otherProjects, id: \.rootPath) { p in
                            Text(p.displayName).tag(p.rootPath)
                        }
                        Divider()
                        Text("Browse…").tag(Self.browseTag)
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("newTabPicker.project")

                    Toggle("New worktree in that project", isOn: $selection.useWorktree)
                        .disabled(activeRepo == nil)
                        .accessibilityIdentifier("newTabPicker.projectWorktree")
                }
            }

            if selection.useWorktree, let repo = activeRepo {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Base branch").font(.caption).foregroundStyle(.secondary)
                        if isLoadingBranches { ProgressView().controlSize(.small) }
                    }
                    Picker("Base branch", selection: Binding(
                        get: { selection.baseBranch ?? "" },
                        set: { selection.baseBranch = $0.isEmpty ? nil : $0 }
                    )) {
                        Text("Repository default").tag("")
                        ForEach(branches, id: \.self) { b in Text(b).tag(b) }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("newTabPicker.branch")
                }
                .task(id: repo) { await loadBranches(repo) }
            }
        }
        .task(id: repoRoot) {
            guard let repo = repoRoot else { return }
            currentBranch = await Task.detached(priority: .userInitiated) {
                GitRunner.shared.executeOutput(["rev-parse", "--abbrev-ref", "HEAD"], in: repo)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }.value
        }
    }

    private static let browseTag = "\u{0}browse"

    private func setLocation(_ location: Location) {
        switch location {
        case .thisWorktree:
            selection.projectPath = nil
            selection.useWorktree = false
        case .newWorktree:
            selection.projectPath = nil
            selection.useWorktree = true
        case .otherProject:
            selection.projectPath = ""
            selection.useWorktree = false
        }
        selection.baseBranch = nil
    }

    private func pickProject(_ path: String) {
        if path == Self.browseTag {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.prompt = "Choose"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            selection.projectPath = WorktreeManager().repoRoot(for: url.path) ?? url.path
        } else {
            selection.projectPath = path
        }
        selection.baseBranch = nil
    }

    private func loadBranches(_ repo: String) async {
        guard branchesRepo != repo else { return }
        isLoadingBranches = true
        let loaded = await branchesLoader(repo)
        branches = loaded.branches
        branchesRepo = repo
        if selection.baseBranch == nil,
           let idx = AutomationFormChoices.defaultBranchSelection(branches: loaded.branches, default: loaded.defaultBranch) {
            selection.baseBranch = loaded.branches[idx]
        }
        isLoadingBranches = false
    }
}
