import Dispatch
import Foundation
import XCTest
import KouenIPC
@testable import KouenCore

final class JSONStoreConcurrencyTests: XCTestCase {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-store-concurrency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Shared concurrency test pattern: runs `workers * iterationsPerWorker` concurrent
    /// mutations across threads, joins deterministically via `DispatchQueue.concurrentPerform`,
    /// and verifies the reloaded on-disk state matches the in-memory state (no out-of-order write
    /// clobbering a newer snapshot).
    private func assertConcurrentWritersPersistAllUpdates(
        workers: Int = 8,
        iterationsPerWorker: Int = 25,
        mutate: @Sendable (Int, Int) -> Void,
        verify: () throws -> Void
    ) throws {
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for iter in 0..<iterationsPerWorker {
                mutate(worker, iter)
            }
        }
        try verify()
    }

    func testAutomationStoreConcurrentWritesNoLostUpdate() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("automations.json")
        let store = AutomationStore(url: url)

        try assertConcurrentWritersPersistAllUpdates(
            mutate: { worker, iter in
                store.create(
                    repoPath: "/repo/\(worker)",
                    workspaceID: nil,
                    agent: "claude",
                    prompt: "task-\(worker)-\(iter)",
                    intervalMinutes: 15
                )
            },
            verify: {
                let inMemory = Set(store.list().map(\.id))
                let reloaded = Set(AutomationStore(url: url).list().map(\.id))
                XCTAssertEqual(inMemory.count, 200)
                XCTAssertEqual(reloaded, inMemory)
            }
        )
    }

    func testPasteBufferStoreConcurrentWritesNoLostUpdate() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("paste-buffers.json")
        let config = PasteBufferStore.Configuration(maxBuffers: 500, maxTotalBytes: 1_048_576)
        let store = PasteBufferStore(url: url, configuration: config)

        try assertConcurrentWritersPersistAllUpdates(
            mutate: { worker, iter in
                store.set(Data("buf-\(worker)-\(iter)".utf8), name: "w\(worker)-i\(iter)")
            },
            verify: {
                let inMemory = Set(store.list().map(\.name))
                let reloaded = Set(PasteBufferStore(url: url, configuration: config).list().map(\.name))
                XCTAssertEqual(inMemory.count, 200)
                XCTAssertEqual(reloaded, inMemory)
            }
        )
    }

    func testSavedLayoutStoreConcurrentWritesNoLostUpdate() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("saved-layouts.json")
        let store = SavedLayoutStore(url: url)

        try assertConcurrentWritersPersistAllUpdates(
            mutate: { worker, iter in
                store.create(name: "layout-\(worker)-\(iter)", shape: .leaf)
            },
            verify: {
                let inMemory = Set(store.list().map(\.id))
                let reloaded = Set(SavedLayoutStore(url: url).list().map(\.id))
                XCTAssertEqual(inMemory.count, 200)
                XCTAssertEqual(reloaded, inMemory)
            }
        )
    }

    func testAgentRoutingRuleStoreConcurrentWritesNoLostUpdate() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("agent-routing-rules.json")
        let store = AgentRoutingRuleStore(url: url)

        try assertConcurrentWritersPersistAllUpdates(
            mutate: { worker, iter in
                store.create(
                    kind: .path,
                    pattern: "/repo/\(worker)/\(iter)",
                    targetAgent: .codex
                )
            },
            verify: {
                let inMemory = Set(store.list().map(\.id))
                let reloaded = Set(AgentRoutingRuleStore(url: url).list().map(\.id))
                XCTAssertEqual(inMemory.count, 200)
                XCTAssertEqual(reloaded, inMemory)
            }
        )
    }

    func testTaskStoreConcurrentWritesNoLostUpdate() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tasks.json")
        let store = TaskStore(url: url)
        let sessionID = UUID()

        try assertConcurrentWritersPersistAllUpdates(
            mutate: { worker, iter in
                store.create(sessionID: sessionID, title: "task-\(worker)-\(iter)")
            },
            verify: {
                let inMemory = Set(store.list().map(\.id))
                let reloaded = Set(TaskStore(url: url).list().map(\.id))
                XCTAssertEqual(inMemory.count, 200)
                XCTAssertEqual(reloaded, inMemory)
            }
        )
    }

    func testEnvironmentStoreConcurrentWritesNoLostUpdate() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("environment.json")
        let store = EnvironmentStore(url: url)

        try assertConcurrentWritersPersistAllUpdates(
            mutate: { worker, iter in
                store.set("val-\(worker)-\(iter)", key: "KEY_\(worker)_\(iter)")
            },
            verify: {
                let inMemory = store.resolved(sessionID: nil)
                let reloaded = EnvironmentStore(url: url).resolved(sessionID: nil)
                XCTAssertEqual(inMemory.count, 200)
                XCTAssertEqual(reloaded, inMemory)
            }
        )
    }

    func testOptionStoreConcurrentWritesNoLostUpdate() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("options.json")
        let store = OptionStore(url: url)

        try assertConcurrentWritersPersistAllUpdates(
            mutate: { worker, iter in
                store.set(.string("val-\(worker)-\(iter)"), key: "opt-\(worker)-\(iter)")
            },
            verify: {
                let inMemory = Dictionary(
                    uniqueKeysWithValues: store.snapshot().map { ($0.0.key, $0.1) }
                )
                let reloaded = Dictionary(
                    uniqueKeysWithValues: OptionStore(url: url).snapshot().map { ($0.0.key, $0.1) }
                )
                XCTAssertEqual(inMemory.count, 200 + OptionStore.builtinDefaults.count)
                XCTAssertEqual(reloaded, inMemory)
            }
        )
    }
}
