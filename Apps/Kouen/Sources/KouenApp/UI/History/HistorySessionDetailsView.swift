import KouenCore
import SwiftUI

struct HistorySessionDetailsView: View {
    let record: AgentSessionRecord
    let projectRoot: (String) -> String
    let recoverTurnProjects: (AgentSessionRecord) async -> AgentSessionHistoryModel.RecoveredTurnProjects?
    @State private var recoveredState: (id: String, value: AgentSessionHistoryModel.RecoveredTurnProjects)?

    /// Same-session result survives live updates (no flicker); another session's is dropped.
    nonisolated static func visibleRecovery<T>(_ stored: (id: String, value: T)?, currentID: String) -> T? {
        guard let stored, stored.id == currentID else { return nil }
        return stored.value
    }

    private var recovered: AgentSessionHistoryModel.RecoveredTurnProjects? {
        Self.visibleRecovery(recoveredState, currentID: record.id)
    }

    private var hasAvailableWorktree: Bool {
        var isDirectory: ObjCBool = false
        return record.worktreeAvailable
            && FileManager.default.fileExists(atPath: record.projectPath, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// Re-recover when the session changes, or when it grows while some turn still lacks a
    /// project; the previous result stays on screen while the new one loads.
    nonisolated static func recoveryKey(for record: AgentSessionRecord) -> String {
        let needsRecovery = record.latestTurns.contains { $0.projectPath == nil }
        return "\(record.id)|\(needsRecovery ? record.messageCount : -1)"
    }

    private var cleanPrompt: String? {
        let prompt = record.firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return prompt.isEmpty ? nil : prompt
    }

    var body: some View {
        let c = KouenDesign.chrome
        let turns = recovered?.turns ?? record.latestTurns
        let sessionRoot = projectRoot(record.projectPath)
        let roots = turns.map { turn in
            let path = turn.projectPath ?? record.projectPath
            return recovered?.roots[path] ?? projectRoot(path)
        }
        let showProjects = roots.contains { $0 != sessionRoot }
        let latestTurns = showProjects ? turns : Array(turns.suffix(4))
        VStack(alignment: .leading, spacing: 7) {
            detailSection(title: HistoryStrings.firstPrompt) {
                if let cleanPrompt {
                    Text(cleanPrompt)
                        .font(KouenDesign.Typography.SUI.history(.label))
                        .foregroundStyle(Color(nsColor: c.textSecondary))
                        .textSelection(.enabled)
                        .lineLimit(5)
                } else {
                    unavailableText(HistoryStrings.noPrompt)
                }
            }

            detailSection(title: HistoryStrings.latestTurns) {
                if latestTurns.isEmpty {
                    unavailableText(HistoryStrings.noTurns)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(latestTurns.enumerated()), id: \.offset) { index, turn in
                            VStack(alignment: .leading, spacing: 2) {
                                if showProjects && (index == 0 || roots[index] != roots[index - 1]) {
                                    Text(ProjectGroupResolver.projectGroupDisplayName(forRootPath: roots[index]))
                                        .font(KouenDesign.Typography.SUI.history(.label, weight: .semibold))
                                        .foregroundStyle(Color(nsColor: c.textPrimary))
                                        .lineLimit(1)
                                        .help(roots[index])
                                }
                                Text(turn.role == "YOU" ? HistoryStrings.you : HistoryStrings.agent)
                                    .font(KouenDesign.Typography.SUI.history(.caption, weight: .semibold))
                                    .foregroundStyle(Color(nsColor: c.textTertiary))
                                Text(turn.content.trimmingCharacters(in: .whitespacesAndNewlines))
                                    .font(KouenDesign.Typography.SUI.history(.label))
                                    .foregroundStyle(Color(nsColor: c.textSecondary))
                                    .textSelection(.enabled)
                                    .lineLimit(4)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 4) {
                Image(systemName: hasAvailableWorktree ? "folder" : "folder.badge.questionmark")
                Text(hasAvailableWorktree ? HistoryStrings.worktreeAvailableDetail : HistoryStrings.worktreeUnavailableDetail)
            }
            .font(KouenDesign.Typography.SUI.history(.caption, weight: .medium))
            .foregroundStyle(Color(nsColor: hasAvailableWorktree ? c.success : c.danger))

            if let usage = record.usage {
                detailSection(title: HistoryStrings.usage) {
                    HStack(spacing: 8) {
                        usageValue(HistoryStrings.context, value: usage.contextTokens ?? usage.inputTokens)
                        usageValue(HistoryStrings.output, value: usage.outputTokens)
                        if let cost = usage.totalCostUSD {
                            Text(String(format: "$%.3f", cost))
                                .font(KouenDesign.Typography.SUI.history(.caption, weight: .medium))
                                .foregroundStyle(Color(nsColor: c.textSecondary))
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Not keyed on the whole record: a live update must not blank the headers or re-read
        // the transcript unless turns without a project are still present (see `recoveryKey`).
        .task(id: Self.recoveryKey(for: record)) {
            let projects = await recoverTurnProjects(record)
            if !Task.isCancelled, let projects { recoveredState = (record.id, projects) }
        }
    }

    @ViewBuilder
    private func detailSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(KouenDesign.Typography.SUI.history(.caption, weight: .bold))
                .foregroundStyle(Color(nsColor: KouenDesign.chrome.textTertiary))
            content()
        }
    }

    private func unavailableText(_ text: String) -> some View {
        Text(text)
            .font(KouenDesign.Typography.SUI.history(.caption))
            .foregroundStyle(Color(nsColor: KouenDesign.chrome.textTertiary))
    }

    @ViewBuilder
    private func usageValue(_ title: String, value: Int?) -> some View {
        if let value {
            HStack(spacing: 2) {
                Text(HistoryStrings.labelColon(title))
                    .foregroundStyle(Color(nsColor: KouenDesign.chrome.textTertiary))
                Text(String(value))
                    .foregroundStyle(Color(nsColor: KouenDesign.chrome.textSecondary))
            }
            .font(KouenDesign.Typography.SUI.history(.caption, weight: .medium))
        }
    }
}
