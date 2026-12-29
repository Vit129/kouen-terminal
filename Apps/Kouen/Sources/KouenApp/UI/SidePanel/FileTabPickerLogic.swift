import CoreGraphics
import Foundation

struct FileTabPickerInput: Equatable, Sendable {
    let id: UUID
    let path: String
    let isDirty: Bool
}

struct FileTabPickerItem: Equatable, Identifiable, Sendable {
    let id: UUID
    let path: String
    let displayTitle: String
    let isDirty: Bool
    let isActive: Bool
}

/// Pure rules for deciding when the files section switches from inline tabs to a drop-down
/// and how duplicate filenames are disambiguated with their parent folder.
enum FileTabPickerLogic {
    static let maxInlineTabs = 5
    static let minInlineWidth: CGFloat = 420

    static func usesDropdown(tabCount: Int, availableWidth: CGFloat) -> Bool {
        tabCount > maxInlineTabs || availableWidth < minInlineWidth
    }

    static func makeItems(tabs: [FileTabPickerInput], activeID: UUID?) -> [FileTabPickerItem] {
        let groupedByName = Dictionary(grouping: tabs) { lastPathComponent($0.path) }
        var titlesByID: [UUID: String] = [:]

        for (name, group) in groupedByName {
            if group.count == 1, let only = group.first {
                titlesByID[only.id] = name
                continue
            }
            let componentsByID = Dictionary(
                uniqueKeysWithValues: group.map { ($0.id, pathComponents($0.path)) }
            )
            let maxDepth = componentsByID.values.map(\.count).max() ?? 1
            for tab in group {
                let parts = componentsByID[tab.id] ?? [name]
                var chosen = suffix(of: parts, depth: min(2, parts.count))
                for depth in 2...max(2, maxDepth) {
                    let candidate = suffix(of: parts, depth: min(depth, parts.count))
                    let collides = group.contains { other in
                        guard other.id != tab.id else { return false }
                        let otherParts = componentsByID[other.id] ?? []
                        return suffix(of: otherParts, depth: min(depth, otherParts.count)) == candidate
                    }
                    chosen = candidate
                    if !collides { break }
                }
                titlesByID[tab.id] = chosen
            }
        }

        return tabs.map { tab in
            FileTabPickerItem(
                id: tab.id,
                path: tab.path,
                displayTitle: titlesByID[tab.id] ?? lastPathComponent(tab.path),
                isDirty: tab.isDirty,
                isActive: tab.id == activeID
            )
        }
    }

    private static func lastPathComponent(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    private static func pathComponents(_ path: String) -> [String] {
        (path as NSString).pathComponents.filter { $0 != "/" && !$0.isEmpty }
    }

    private static func suffix(of components: [String], depth: Int) -> String {
        guard !components.isEmpty else { return "" }
        return components.suffix(max(1, depth)).joined(separator: "/")
    }
}
