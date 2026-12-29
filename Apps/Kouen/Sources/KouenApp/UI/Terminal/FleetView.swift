import KouenCore
import KouenIPC
import SwiftUI

/// The words of one row under the Agents and Waiting filters.
struct FleetRowText: Equatable {
    let title: String
    /// What the agent asks for while it waits, otherwise where it works.
    let detail: String?
    let help: String

    init(item: FleetSessionItem, name: SessionName?) {
        title = name?.title ?? item.title
        let question = item.isWaiting
            ? item.notificationText?.split(whereSeparator: \.isWhitespace).joined(separator: " ") : nil
        let place = name?.subtitle ?? item.gitBranch.map { "⎇ \($0)" }
        detail = question.flatMap { $0.isEmpty ? nil : $0 } ?? place
        // The id stays reachable here: it is the only difference between two blank shells.
        help = [title, place, item.cwd, "\(item.workspaceName) · \(item.shortID)"]
            .compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func empty(for filter: ProjectTabFilter) -> (title: String, detail: String) {
        filter == .waiting
            ? ("Nothing needs you", "Agents that stop to ask you something appear here.")
            : ("No agents running", "Start Claude or another agent in a terminal and it appears here.")
    }
}

struct FleetRowView: View {
    let item: FleetSessionItem

    var body: some View {
        let chrome = KouenDesign.chrome
        let text = FleetRowText(item: item, name: tab.map { tabSessionName($0) })
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(text.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(nsColor: chrome.textPrimary))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let agentName = item.agentName {
                        Text(agentName)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(nsColor: chrome.textTertiary))
                            .fixedSize()
                    }
                }
                if let detail = text.detail {
                    Text(detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color(nsColor: item.isWaiting ? chrome.waiting : chrome.textSecondary))
                        .lineLimit(item.isWaiting ? 2 : 1)
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background {
            if item.isActive {
                RoundedRectangle(cornerRadius: KouenDesign.Radius.card, style: .continuous)
                    .fill(Color(nsColor: chrome.rowHoverFill))
            }
        }
        .help(text.help)
        .accessibilityAddTraits(item.isActive ? .isSelected : [])
    }

    private var tab: KouenIPC.Tab? {
        SessionCoordinator.shared.snapshot.workspaces.lazy
            .flatMap(\.sessions).flatMap(\.tabs)
            .first { $0.id.uuidString == item.tabID }
    }

    private var statusColor: Color {
        switch item.status {
        case .waiting: Color(nsColor: BoardColumnKind.needsAttention.color)
        case .error: .red
        case .done: Color(nsColor: BoardColumnKind.done.color)
        default: item.activity == "working"
            ? Color(nsColor: BoardColumnKind.running.color) : .secondary.opacity(0.4)
        }
    }
}
