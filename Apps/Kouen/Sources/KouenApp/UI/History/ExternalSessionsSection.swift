import KouenCore
import SwiftUI

/// "From mobile & Desktop" at the top of Session History. Shows nothing when there are no rows.
struct ExternalSessionsSection: View {
    let model: ExternalSessionsModel

    var body: some View {
        let c = KouenDesign.chrome
        if !model.rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("From mobile & Desktop")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(nsColor: c.textTertiary))
                ForEach(model.rows) { row($0) }
                Divider().overlay(Color(nsColor: c.border))
            }
            .accessibilityIdentifier("list_externalSessions_history")
        }
    }

    private func row(_ row: ExternalSessionRow) -> some View {
        let c = KouenDesign.chrome
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.session.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(nsColor: c.textPrimary))
                    .lineLimit(1)
                    .help(row.session.title)
                HStack(spacing: 4) {
                    Text(row.session.origin.rawValue)
                        .font(.system(size: 8, weight: .semibold))
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(Color(nsColor: c.surfaceElevated))
                        .cornerRadius(3)
                        .foregroundStyle(Color(nsColor: c.textSecondary))
                        .fixedSize()
                    detail(row)
                }
                .font(.system(size: 9))
                .foregroundStyle(Color(nsColor: c.textTertiary))
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            openButton(row)
            .controlSize(.small)
            .disabled(row.plan == .unavailable)
            .fixedSize()
            .help(Self.help(row))
            .accessibilityIdentifier("btn_openExternalSession_history")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color(nsColor: c.accent).opacity(0.4), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func openButton(_ row: ExternalSessionRow) -> some View {
        let open = { () -> Void in Task { await model.open(row.session) } }
        if row.plan == .resume {
            Button("Open", action: open).buttonStyle(.borderedProminent).tint(Color(nsColor: KouenDesign.chrome.accent))
        } else {
            Button(row.plan == .copy ? "Open copy" : "Open", action: open).buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func detail(_ row: ExternalSessionRow) -> some View {
        let c = KouenDesign.chrome
        if row.plan == .unavailable {
            Text("Folder not found").foregroundStyle(Color(nsColor: c.danger)).help(row.session.projectPath)
        } else {
            if row.live == .elsewhere {
                Text("● running in \(row.session.origin.rawValue)").foregroundStyle(Color(nsColor: c.success))
            }
            Text(row.session.projectName).help(row.session.projectPath)
            Text(row.session.updatedAt, format: .relative(presentation: .numeric, unitsStyle: .narrow))
        }
    }

    static func help(_ row: ExternalSessionRow) -> String {
        switch row.plan {
        case .copy:
            return "This session may still be open in \(row.session.origin.rawValue). Kouen continues in a copy so no messages are lost."
        case .unavailable: return "\(row.session.projectPath) does not exist on this Mac"
        case .resume, .alreadyInKouen: return "Continue this session in a new tab"
        }
    }
}
