import Foundation

/// Pure grouping and ordering rules for the History list. UI text comes in through `Labels`
/// so this stays free of user-visible strings.
public enum AgentHistoryGrouping {
    public struct Labels: Sendable {
        public let unknownProject: String
        public let currentProject: @Sendable (String) -> String

        public init(unknownProject: String, currentProject: @escaping @Sendable (String) -> String) {
            self.unknownProject = unknownProject
            self.currentProject = currentProject
        }
    }

    public struct ProjectGroup: Sendable, Equatable {
        public let root: String
        public let title: String
        public let records: [AgentSessionRecord]
    }

    /// Newest first; equal timestamps fall back to id so the order is stable across scans.
    public static func newestFirst(_ records: [AgentSessionRecord]) -> [AgentSessionRecord] {
        records.sorted {
            if $0.updatedAt == $1.updatedAt { return $0.id < $1.id }
            return $0.updatedAt > $1.updatedAt
        }
    }

    public static func projectName(forRoot root: String, unknown: String) -> String {
        let name = (root as NSString).lastPathComponent
        return name.isEmpty ? unknown : name
    }

    /// Groups records by repository root in first-seen order. The active root is pinned first;
    /// two roots sharing a name are told apart by their parent directory.
    public static func projectGroups(
        records: [AgentSessionRecord],
        rootFor: (String) -> String,
        activeRoot: String?,
        labels: Labels
    ) -> [ProjectGroup] {
        var orderedRoots: [String] = []
        var byProject: [String: [AgentSessionRecord]] = [:]
        for record in records {
            let root = rootFor(record.projectPath)
            if byProject[root] == nil { orderedRoots.append(root) }
            byProject[root, default: []].append(record)
        }

        if let activeRoot, let index = orderedRoots.firstIndex(of: activeRoot) {
            orderedRoots.remove(at: index)
            orderedRoots.insert(activeRoot, at: 0)
        }

        let name: (String) -> String = { projectName(forRoot: $0, unknown: labels.unknownProject) }
        let nameCounts = Dictionary(grouping: orderedRoots, by: name).mapValues(\.count)
        return orderedRoots.compactMap { root in
            guard let records = byProject[root] else { return nil }
            let rootName = name(root)
            let label = nameCounts[rootName, default: 0] > 1
                ? "\(rootName) · \((root as NSString).deletingLastPathComponent)"
                : rootName
            return ProjectGroup(root: root, title: root == activeRoot ? labels.currentProject(label) : label, records: records)
        }
    }
}
