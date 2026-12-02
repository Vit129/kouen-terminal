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
    var otherProjectIsGitRepo: Bool = true
    var onBrowseComplete: () -> Void = {}

    @State private var branches: [String] = []
    @State private var branchesRepo: String?
    @State private var isLoadingBranches = false
    @State private var currentBranch: String?

    private typealias Location = NewTabAgentPickerLogic.Location

    private var location: Location { NewTabAgentPickerLogic.location(of: selection) }

    /// Repo the worktree/branch controls act on: the picked project, else the current one.
    private var activeRepo: String? {
        NewTabAgentPickerLogic.target(selection, cwd: "", repoRoot: repoRoot).repoRoot.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Projects other than the current one, plus a browsed folder not in the list yet.
    private var otherProjects: [AutomationFormChoices.Project] {
        NewTabAgentPickerLogic.otherProjectChoices(
            projects: projects,
            repoRoot: repoRoot,
            selectedPath: selection.projectPath
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Where").font(.caption).foregroundStyle(.secondary)
                // Pure SwiftUI button segments instead of `Picker.pickerStyle(.segmented)`:
                // inside a SwiftUI `.popover` on macOS, AppKit's bridged `SwiftUISegmentedControl`
                // failed to respond to clicks on the third segment ("Other project") across both
                // computed-Binding and `@State` + `.onChange` setups.
                HStack(spacing: 2) {
                    ForEach(Location.allCases, id: \.self) { choice in
                        let isSelected = location == choice
                        Button {
                            NewTabAgentPickerLogic.applyLocation(choice, to: &selection)
                        } label: {
                            Text(locationTitle(choice))
                                .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .padding(.horizontal, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(isSelected ? Color(nsColor: .controlColor) : Color.clear)
                                        .shadow(color: isSelected ? Color.black.opacity(0.12) : .clear, radius: 1, y: 0.5)
                                )
                                .foregroundStyle(isSelected ? .primary : .secondary)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityIdentifier("newTabPicker.workspace.\(locationID(choice))")
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("newTabPicker.workspace")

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
                        .disabled(activeRepo == nil || !otherProjectIsGitRepo)
                        .accessibilityIdentifier("newTabPicker.projectWorktree")

                    if let path = selection.projectPath, !path.isEmpty, !otherProjectIsGitRepo {
                        Text("Worktree requires a git repository")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if selection.useWorktree, let repo = activeRepo, selection.projectPath == nil || otherProjectIsGitRepo {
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

    private func locationTitle(_ loc: Location) -> String {
        switch loc {
        case .thisWorktree: return "This worktree"
        case .newWorktree: return "New worktree"
        case .otherProject: return "Other project"
        }
    }

    private func locationID(_ loc: Location) -> String {
        switch loc {
        case .thisWorktree: return "thisWorktree"
        case .newWorktree: return "newWorktree"
        case .otherProject: return "otherProject"
        }
    }

    private func pickProject(_ path: String) {
        if path == Self.browseTag {
            // Defer past the Picker's menu-tracking loop and present asynchronously with `begin`
            // so NSOpenPanel doesn't nest inside menu tracking. The transient popover closes when
            // NSOpenPanel takes key; `selection` is held in TerminalTabBarModel and `onBrowseComplete`
            // re-opens the popover with the resolved folder.
            DispatchQueue.main.async {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.allowsMultipleSelection = false
                panel.prompt = "Choose"
                panel.begin { response in
                    Task { @MainActor in
                        if response == .OK, let url = panel.url {
                            let resolved = await Task.detached(priority: .utility) {
                                ProjectStore.repositoryProjectPath(url.path)
                            }.value
                            selection.projectPath = resolved
                            selection.baseBranch = nil
                        }
                        onBrowseComplete()
                    }
                }
            }
            return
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
