import Foundation

/// File changes under a worktree, at most about one per second. Changes that arrive while the
/// consumer is busy collapse into one. Git metadata and build folders are ignored.
enum WorktreeChanges {
    static func stream(root: String) -> AsyncStream<Void> {
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watcher = FileTreeWatcher()
        let start = Task { await watcher.startWatching(rootPath: root) { continuation.yield() } }
        continuation.onTermination = { _ in
            Task {
                await start.value
                await watcher.stopWatching()
            }
        }
        var iterator = events.makeAsyncIterator()
        var isFirst = true
        return AsyncStream {
            guard !Task.isCancelled else { return nil }
            if !isFirst {
                do { try await Task.sleep(for: .seconds(1)) } catch { return nil }
            }
            guard !Task.isCancelled else { return nil }
            isFirst = false
            return await iterator.next()
        }
    }
}
