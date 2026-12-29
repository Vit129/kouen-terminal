import KouenCore
import SwiftUI

/// All, Sessions, Files or Commands; with Sessions also the project and the agent.
struct PaletteFilterBar: View {
    let model: PaletteModel

    var body: some View {
        HStack(spacing: KouenDesign.Spacing.sm) {
            ForEach(PaletteFilter.allCases, id: \.self) { filter in
                Button { model.select(filter: filter) } label: { chip(filter.rawValue, isOn: model.filter == filter) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.filter == filter ? .isSelected : [])
                    .accessibilityIdentifier("btn_filter\(filter.rawValue)_commandPalette")
            }
            Spacer(minLength: 0)
            if model.filter == .sessions {
                menu(
                    "Project", chosen: model.projectFilter.map { model.history.projectName(of: $0) },
                    options: model.history.projects.map { ($0, model.history.projectName(of: $0)) }
                ) { model.narrow(project: $0, agent: model.agentFilter) }
                menu(
                    "Agent", chosen: model.agentFilter?.displayName,
                    options: model.history.agents.map { ($0, $0.displayName) }
                ) { model.narrow(project: model.projectFilter, agent: $0) }
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
        .help("Tab moves to the next filter")
    }

    private func menu<Value: Hashable>(
        _ title: String, chosen: String?, options: [(Value, String)], choose: @escaping (Value?) -> Void
    ) -> some View {
        Menu {
            Button("All") { choose(nil) }
            Divider()
            ForEach(options, id: \.0) { value, name in Button(name) { choose(value) } }
        } label: {
            chip("\(title): \(chosen ?? "All") ▾", isOn: chosen != nil)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityIdentifier("menu_filter\(title)_commandPalette")
    }

    private func chip(_ title: String, isOn: Bool) -> some View {
        let c = KouenDesign.chrome
        return Text(title)
            .font(KouenDesign.Typography.SUI.body)
            .foregroundStyle(Color(nsColor: isOn ? c.textPrimary : c.textSecondary))
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color(nsColor: isOn ? c.accent.withAlphaComponent(0.22) : c.surfaceElevated)))
            .contentShape(Capsule())
    }
}

/// The past session that is selected, and what can be done with it.
struct PaletteHistoryPreview: View {
    let entry: PaletteHistoryEntry
    let projectName: String
    let open: () -> Void
    let close: () -> Void
    @State private var copied: String?

    var body: some View {
        let c = KouenDesign.chrome
        VStack(alignment: .leading, spacing: KouenDesign.Spacing.md) {
            Text(entry.title)
                .font(KouenDesign.Typography.SUI.paletteTitle)
                .foregroundStyle(Color(nsColor: c.textPrimary))
                .lineLimit(2)
            Text([entry.agentKind.displayName, projectName, entry.record?.gitBranch].compactMap(\.self).joined(separator: " · "))
                .font(KouenDesign.Typography.SUI.caption)
                .foregroundStyle(Color(nsColor: c.textSecondary))
                .lineLimit(2)
            ScrollView {
                VStack(alignment: .leading, spacing: KouenDesign.Spacing.md) { conversation }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !PaletteHistoryCommands.canOpen(entry) {
                Text("Folder not found: \(entry.projectPath)")
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(nsColor: c.danger))
            } else if entry.external?.live == .elsewhere {
                Text("Still running elsewhere, so it continues in a copy")
                    .font(KouenDesign.Typography.SUI.caption)
                    .foregroundStyle(Color(nsColor: c.success))
            }
            VStack(spacing: KouenDesign.Spacing.sm) { buttons }
                .buttonStyle(.plain)
        }
        .padding(KouenDesign.Spacing.lg)
    }

    @ViewBuilder
    private var conversation: some View {
        if let record = entry.record {
            let turns = record.latestTurns
            let answer = turns.last { $0.role != "YOU" }?.content
            section("You asked", record.firstPrompt, lines: 6)
            section("Latest answer", answer ?? "", lines: 12)
            section("Before that", turns.dropLast().suffix(3).map { "\($0.role == "YOU" ? "You" : "Agent"): \($0.content.trimmingCharacters(in: .whitespacesAndNewlines))" }.joined(separator: "\n\n"), lines: 24)
            if let usage = record.usage { section("Usage", Self.summary(of: usage), lines: 2) }
        } else {
            section("Transcript", "Not read yet. It appears here after the next scan.", lines: 2)
        }
    }

    static func summary(of usage: AgentUsage) -> String {
        [
            (usage.contextTokens ?? usage.inputTokens).map { "Context \($0.formatted())" },
            usage.outputTokens.map { "Output \($0.formatted())" },
            usage.totalCostUSD.map { String(format: "$%.3f", $0) },
        ].compactMap(\.self).joined(separator: " · ")
    }

    @ViewBuilder
    private func section(_ title: String, _ text: String, lines: Int) -> some View {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(KouenDesign.Typography.SUI.sectionLabel)
                    .foregroundStyle(Color(nsColor: KouenDesign.chrome.textTertiary))
                Text(text)
                    .font(KouenDesign.Typography.SUI.body)
                    .foregroundStyle(Color(nsColor: KouenDesign.chrome.textPrimary))
                    .lineLimit(lines)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        Button(action: open) { label(PaletteHistoryCommands.openTitle(entry), keys: "↩", isMain: true) }
            .disabled(!PaletteHistoryCommands.canOpen(entry))
            .accessibilityIdentifier("btn_openPastSession_commandPalette")
        Button { copy("command") { PaletteHistoryCommands.copyResumeCommand(entry) } } label: {
            label(copied == "command" ? "Copied" : "Copy resume command", keys: "⌘C")
        }
        .keyboardShortcut("c", modifiers: .command)
        .accessibilityIdentifier("btn_copyResumeCommand_commandPalette")
        Button { copy("id") { AgentSessionCommands.copy(entry.id) } } label: {
            label(copied == "id" ? "Copied" : "Copy session ID", keys: "⇧⌘C")
        }
        .keyboardShortcut("c", modifiers: [.command, .shift])
        .accessibilityIdentifier("btn_copySessionID_commandPalette")
        if !PaletteHistoryCommands.handoffTargets(entry).isEmpty {
            Menu { PaletteHandoffItems(entry: entry, close: close) } label: { label("Hand off to another agent", keys: "⌘↩") }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .accessibilityIdentifier("menu_handOff_commandPalette")
        }
    }

    /// ⌘C still copies text the user has marked, in the search field or in the conversation.
    private func copy(_ what: String, run: () -> Void) {
        if what == "command", let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.selectedRange().length > 0 {
            return text.copy(nil)
        }
        run()
        copied = what
    }

    private func label(_ title: String, keys: String, isMain: Bool = false) -> some View {
        let c = KouenDesign.chrome
        return HStack {
            Text(title).font(isMain ? KouenDesign.Typography.SUI.bodyStrong : KouenDesign.Typography.SUI.body)
            Spacer()
            Text(keys).font(KouenDesign.Typography.SUI.caption).foregroundStyle(Color(nsColor: c.textSecondary))
        }
        .foregroundStyle(Color(nsColor: c.textPrimary))
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: KouenDesign.Radius.control, style: .continuous)
                .fill(Color(nsColor: isMain ? c.accent.withAlphaComponent(0.3) : c.surfaceElevated))
        )
        .contentShape(Rectangle())
    }
}

/// The same actions in the menu of a row.
struct PaletteHistoryMenu: View {
    let entry: PaletteHistoryEntry
    let close: () -> Void

    var body: some View {
        Button(PaletteHistoryCommands.openTitle(entry)) {
            close()
            CommandPaletteController.split(of: nil)?.openPastSession(entry)
        }
        .disabled(!PaletteHistoryCommands.canOpen(entry))
        Divider()
        Button("Copy resume command") { PaletteHistoryCommands.copyResumeCommand(entry) }
        Button("Copy session ID") { AgentSessionCommands.copy(entry.id) }
        Divider()
        PaletteHandoffItems(entry: entry, close: close)
    }
}

private struct PaletteHandoffItems: View {
    let entry: PaletteHistoryEntry
    let close: () -> Void

    var body: some View {
        ForEach(PaletteHistoryCommands.handoffTargets(entry), id: \.self) { agent in
            Button("Hand off to \(agent.displayName)") {
                close()
                PaletteHistoryCommands.handOff(entry, to: agent)
            }
        }
    }
}
