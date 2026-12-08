import Foundation
import KouenIPC

/// Daemon-owned Saved Layout storage, mirroring `AutomationStore`'s persistence shape.
/// `SavedLayout` + `PaneLayoutShape` themselves live in `KouenIPC` (see that file for the
/// naming note vs. the pre-existing `LayoutTemplate` enum) — this is just the store.
public final class SavedLayoutStore: @unchecked Sendable {
    private var layouts: [SavedLayout] = []
    private let lock = NSLock()
    private let url: URL

    public init(url: URL = KouenPaths.savedLayoutsURL) {
        self.url = url
        self.layouts = Self.loadFromDisk(at: url)
    }

    public func list() -> [SavedLayout] {
        lock.lock(); defer { lock.unlock() }
        return layouts
    }

    public func get(id: UUID) -> SavedLayout? {
        lock.lock(); defer { lock.unlock() }
        return layouts.first { $0.id == id }
    }

    @discardableResult
    public func create(name: String, shape: PaneLayoutShape) -> SavedLayout {
        lock.lock(); defer { lock.unlock() }
        let layout = SavedLayout(name: name, shape: shape)
        layouts.append(layout)
        saveLocked(layouts)
        return layout
    }

    @discardableResult
    public func delete(id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let index = layouts.firstIndex(where: { $0.id == id }) else {
            return false
        }
        layouts.remove(at: index)
        saveLocked(layouts)
        return true
    }

    private static func loadFromDisk(at url: URL) -> [SavedLayout] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let layouts = try? decoder.decode([SavedLayout].self, from: data) else {
            KouenPaths.backupCorruptFile(at: url, label: "KouenDaemon")
            return []
        }
        return layouts
    }

    private func saveLocked(_ snapshot: [SavedLayout]) {
        try? KouenPaths.ensureDirectories()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(snapshot)
            KouenPaths.atomicWrite(data, to: url, label: "KouenDaemon")
        } catch {
            fputs("KouenDaemon: failed to encode \(url.lastPathComponent): \(error)\n", kouenStderr)
        }
    }
}
