import Foundation

/// Pure naming helper for automation-created git worktrees and branches.
public enum AutomationWorktreeNaming {
    public static func names(automationID: UUID, at date: Date = Date()) -> (folder: String, branch: String) {
        let id8 = String(automationID.uuidString.prefix(8)).lowercased()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        return (folder: "auto-\(id8)-\(stamp)", branch: "auto/\(id8)-\(stamp)")
    }
}
