import XCTest
import KouenIPC
@testable import KouenCore

final class AutomationStoreTests: XCTestCase {
    private func tmpURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("kouen-automations-\(UUID().uuidString).json")
    }

    func testCreateListGetUpdateDeleteRoundTrip() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)

        let created = store.create(repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "ทำต่อ p40", intervalMinutes: 60)
        XCTAssertEqual(store.get(id: created.id)?.prompt, "ทำต่อ p40")
        XCTAssertEqual(store.list().count, 1)

        let updated = store.update(id: created.id, repoPath: nil, agent: nil, prompt: "ทำต่อ p41", intervalMinutes: nil)
        XCTAssertEqual(updated?.prompt, "ทำต่อ p41")

        XCTAssertTrue(store.delete(id: created.id))
        XCTAssertNil(store.get(id: created.id))
        XCTAssertFalse(store.delete(id: created.id))
    }

    func testZeroIntervalNeverDue() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        store.create(repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "manual only", intervalMinutes: 0)

        XCTAssertTrue(store.dueAutomations(asOf: Date().addingTimeInterval(3600)).isEmpty)
    }

    func testPositiveIntervalBecomesDueImmediately() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "recurring", intervalMinutes: 5)

        let due = store.dueAutomations(asOf: Date())
        XCTAssertEqual(due.map(\.id), [created.id])
    }

    func testPausedAutomationNeverDue() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "recurring", intervalMinutes: 5)
        store.setEnabled(id: created.id, enabled: false)

        XCTAssertTrue(store.dueAutomations(asOf: Date()).isEmpty)
    }

    func testRecordRunReschedulesByInterval() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "recurring", intervalMinutes: 5)
        let now = Date()

        let updated = store.recordRun(id: created.id, status: "ok", at: now)
        XCTAssertEqual(updated?.lastRunStatus, "ok")
        XCTAssertEqual(updated?.nextRunAt, now.addingTimeInterval(300))
        XCTAssertTrue(store.dueAutomations(asOf: now).isEmpty, "just-fired automation shouldn't be due again immediately")
    }

    func testRecordRunClearsNextRunAtForRunOnce() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "run once", intervalMinutes: 0)

        let updated = store.recordRun(id: created.id, status: "ok")
        XCTAssertNil(updated?.nextRunAt)
    }

    func testPersistsAcrossReopen() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let created: KouenAutomation
        do {
            let store = AutomationStore(url: url)
            created = store.create(repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "persisted", intervalMinutes: 30)
        }
        let reopened = AutomationStore(url: url)
        XCTAssertEqual(reopened.get(id: created.id)?.prompt, "persisted")
    }

    func testUpdateOnMissingIDReturnsNil() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        XCTAssertNil(store.update(id: UUID(), repoPath: nil, agent: nil, prompt: "nope", intervalMinutes: nil))
    }

    func testLegacyJSONWithoutNewFieldsDecodes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-legacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("automations.json")
        let id = UUID()
        let json = """
        [
          {
            "id": "\(id.uuidString)",
            "repoPath": "/repo",
            "agent": "claude",
            "prompt": "legacy job",
            "intervalMinutes": 60,
            "enabled": true,
            "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-01T00:00:00Z"
          }
        ]
        """
        try json.data(using: .utf8)!.write(to: url)

        let store = AutomationStore(url: url)
        XCTAssertEqual(store.list().count, 1)
        let item = try XCTUnwrap(store.get(id: id))
        XCTAssertEqual(item.effectiveSchedule.kind, .interval)
        XCTAssertEqual(item.intervalMinutes, 60)
        XCTAssertNil(item.schedule)

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files, ["automations.json"])
    }

    func testLegacyManualJSONIsManual() throws {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let id = UUID()
        let json = """
        [
          {
            "id": "\(id.uuidString)",
            "repoPath": "/repo",
            "agent": "claude",
            "prompt": "legacy manual",
            "intervalMinutes": 0,
            "enabled": true,
            "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-01T00:00:00Z"
          }
        ]
        """
        try json.data(using: .utf8)!.write(to: url)

        let store = AutomationStore(url: url)
        let item = try XCTUnwrap(store.get(id: id))
        XCTAssertEqual(item.effectiveSchedule, .manual)
        XCTAssertFalse(item.autoFires)
        XCTAssertTrue(store.dueAutomations(asOf: Date().addingTimeInterval(86400)).isEmpty)
    }

    func testDailyPresetNextRunAndReschedule() throws {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)

        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "daily",
            intervalMinutes: 0, schedule: .daily(hour: 9, minute: 0)
        )
        let next = try XCTUnwrap(created.nextRunAt)
        XCTAssertGreaterThan(next, Date().addingTimeInterval(-60))
        XCTAssertTrue(store.dueAutomations(asOf: Date()).isEmpty)

        let fixedNow = Date(timeIntervalSince1970: 1_796_200_000)
        let recorded = store.recordRun(id: created.id, status: "ok", at: fixedNow)
        let expected = try CronExpression("0 9 * * *").nextRun(after: fixedNow)
        XCTAssertEqual(recorded?.nextRunAt, expected)
    }

    func testAdvanceScheduleDoesNotTouchLastRun() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "precheck",
            intervalMinutes: 10
        )
        let now = Date()
        let advanced = store.advanceSchedule(id: created.id, from: now)
        XCTAssertNil(advanced?.lastRunAt)
        XCTAssertNil(advanced?.lastRunStatus)
        XCTAssertEqual(advanced?.nextRunAt, now.addingTimeInterval(600))
    }

    func testOptionsPersistAndClear() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "opts",
            intervalMinutes: 0,
            schedule: .manual,
            options: AutomationOptions(
                precheckCommand: "git status -s | grep -q .",
                precheckTimeoutSeconds: 45,
                model: "claude-opus-4-5",
                effort: "high"
            )
        )

        let reopened = AutomationStore(url: url)
        let loaded = reopened.get(id: created.id)
        XCTAssertEqual(loaded?.precheckCommand, "git status -s | grep -q .")
        XCTAssertEqual(loaded?.precheckTimeoutSeconds, 45)
        XCTAssertEqual(loaded?.model, "claude-opus-4-5")
        XCTAssertEqual(loaded?.effort, "high")

        let cleared = reopened.update(
            id: created.id, repoPath: nil, agent: nil, prompt: nil, intervalMinutes: nil,
            options: AutomationOptions(precheckCommand: "", model: "", effort: "")
        )
        XCTAssertNil(cleared?.precheckCommand)
        XCTAssertNil(cleared?.model)
        XCTAssertNil(cleared?.effort)
        XCTAssertEqual(cleared?.precheckTimeoutSeconds, 45)
    }

    func testWorkspaceModeAndBaseBranchPersistAndClear() throws {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "wt",
            intervalMinutes: 0,
            schedule: .manual,
            options: AutomationOptions(workspaceMode: "worktree", baseBranch: "main")
        )
        XCTAssertEqual(created.effectiveWorkspaceMode, "worktree")
        XCTAssertEqual(created.baseBranch, "main")

        let reopened = AutomationStore(url: url)
        let loaded = try XCTUnwrap(reopened.get(id: created.id))
        XCTAssertEqual(loaded.workspaceMode, "worktree")
        XCTAssertEqual(loaded.baseBranch, "main")
        XCTAssertEqual(loaded.effectiveWorkspaceMode, "worktree")

        let cleared = reopened.update(
            id: created.id, repoPath: nil, agent: nil, prompt: nil, intervalMinutes: nil,
            options: AutomationOptions(workspaceMode: "", baseBranch: "")
        )
        XCTAssertNil(cleared?.workspaceMode)
        XCTAssertNil(cleared?.baseBranch)
        XCTAssertEqual(cleared?.effectiveWorkspaceMode, "current")
    }

    func testLegacyJSONWithoutGraceDecodesAsUnlimited() throws {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let legacyJSON = """
        [
          {
            "id": "11111111-1111-1111-1111-111111111111",
            "repoPath": "/tmp/legacy-repo",
            "agent": "claude",
            "prompt": "legacy job",
            "intervalMinutes": 60,
            "enabled": true,
            "nextRunAt": "2020-01-01T00:00:00Z",
            "createdAt": "2020-01-01T00:00:00Z",
            "updatedAt": "2020-01-01T00:00:00Z"
          }
        ]
        """
        try legacyJSON.write(to: url, atomically: true, encoding: .utf8)

        let store = AutomationStore(url: url)
        let list = store.list()
        XCTAssertEqual(list.count, 1)
        XCTAssertNil(list[0].graceSeconds)

        let now = Date()
        XCTAssertTrue(store.skipMissed(asOf: now).isEmpty)
        XCTAssertEqual(store.dueAutomations(asOf: now).count, 1)
        XCTAssertEqual(store.list().count, 1)
    }

    func testNewJobGetsTwelveHourDefault() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "default grace",
            intervalMinutes: 60
        )
        XCTAssertEqual(created.graceSeconds, AutomationGrace.defaultSeconds)
    }

    func testExplicitUnlimitedZeroSticks() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "unlimited",
            intervalMinutes: 60,
            options: AutomationOptions(graceSeconds: 0)
        )
        XCTAssertEqual(created.graceSeconds, 0)
    }

    func testUpdateGraceAndClearToUnlimited() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "update grace",
            intervalMinutes: 60
        )
        XCTAssertEqual(created.graceSeconds, 43_200)

        let updated = store.update(
            id: created.id, repoPath: nil, agent: nil, prompt: nil, intervalMinutes: nil,
            options: AutomationOptions(graceSeconds: 3600)
        )
        XCTAssertEqual(updated?.graceSeconds, 3600)

        let cleared = store.update(
            id: created.id, repoPath: nil, agent: nil, prompt: nil, intervalMinutes: nil,
            options: AutomationOptions(graceSeconds: 0)
        )
        XCTAssertEqual(cleared?.graceSeconds, 0)
    }

    func testWithinGraceStillDue() throws {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "within",
            intervalMinutes: 60,
            options: AutomationOptions(graceSeconds: 3600)
        )
        let recorded = try XCTUnwrap(store.recordRun(id: created.id, status: "ok", at: fixedNow))
        let nextRun = try XCTUnwrap(recorded.nextRunAt)
        let asOf = nextRun.addingTimeInterval(3600)

        XCTAssertTrue(store.skipMissed(asOf: asOf).isEmpty)
        XCTAssertEqual(store.dueAutomations(asOf: asOf).map(\.id), [created.id])
    }

    func testBeyondGraceIsSkippedNotFired() throws {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let utc = TimeZone(identifier: "UTC")!
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "beyond",
            intervalMinutes: 60,
            options: AutomationOptions(graceSeconds: 3600)
        )
        let recorded = try XCTUnwrap(store.recordRun(id: created.id, status: "ok", at: fixedNow))
        let oldNext = try XCTUnwrap(recorded.nextRunAt)
        let asOf = oldNext.addingTimeInterval(3601)

        let skipped = store.skipMissed(asOf: asOf, timeZone: utc)
        XCTAssertEqual(skipped.map(\.id), [created.id])
        XCTAssertTrue(store.dueAutomations(asOf: asOf).isEmpty)

        let after = try XCTUnwrap(store.get(id: created.id))
        XCTAssertEqual(after.lastRunStatus, AutomationGrace.missedStatus(scheduled: oldNext, timeZone: utc))
        XCTAssertEqual(after.lastRunAt, fixedNow)
        XCTAssertGreaterThan(try XCTUnwrap(after.nextRunAt), asOf)
    }

    func testUnlimitedAlwaysFiresRegardlessOfAge() throws {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let zeroJob = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "zero",
            intervalMinutes: 60,
            options: AutomationOptions(graceSeconds: 0)
        )
        _ = store.recordRun(id: zeroJob.id, status: "ok", at: fixedNow)

        let asOf = fixedNow.addingTimeInterval(30 * 86_400)
        XCTAssertTrue(store.skipMissed(asOf: asOf).isEmpty)
        XCTAssertEqual(store.dueAutomations(asOf: asOf).map(\.id), [zeroJob.id])
    }

    func testPausedJobNeverMissed() throws {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "paused",
            intervalMinutes: 60,
            options: AutomationOptions(graceSeconds: 3600)
        )
        _ = store.recordRun(id: created.id, status: "ok", at: fixedNow)
        _ = store.setEnabled(id: created.id, enabled: false)

        let asOf = fixedNow.addingTimeInterval(10_000)
        XCTAssertTrue(store.skipMissed(asOf: asOf).isEmpty)
    }

    func testManualJobNeverMissed() {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "manual",
            intervalMinutes: 0,
            schedule: .manual,
            options: AutomationOptions(graceSeconds: 3600)
        )
        XCTAssertFalse(created.autoFires)
        XCTAssertTrue(store.skipMissed(asOf: Date().addingTimeInterval(100_000)).isEmpty)
    }

    func testDailyCronMissedAdvancesToNextSlot() throws {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AutomationStore(url: url)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let created = store.create(
            repoPath: "/repo", workspaceID: nil, agent: "claude", prompt: "daily",
            intervalMinutes: 0,
            schedule: .daily(hour: 9, minute: 0),
            options: AutomationOptions(graceSeconds: 3600)
        )
        let recorded = try XCTUnwrap(store.recordRun(id: created.id, status: "ok", at: fixedNow))
        let scheduled = try XCTUnwrap(recorded.nextRunAt)
        let asOf = scheduled.addingTimeInterval(5 * 3600)

        let skipped = store.skipMissed(asOf: asOf)
        XCTAssertEqual(skipped.map(\.id), [created.id])
        let after = try XCTUnwrap(store.get(id: created.id))
        let expectedNext = try CronExpression("0 9 * * *").nextRun(after: asOf)
        XCTAssertEqual(after.nextRunAt, expectedNext)
    }

    func testLegacyJSONWithoutSessionFieldsDecodesAsFresh() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-legacy-auto-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("automations.json")

        let legacyJSON = """
        [
          {
            "id": "11111111-1111-4111-8111-111111111111",
            "repoPath": "/tmp/legacy-repo",
            "agent": "claude",
            "prompt": "legacy job",
            "intervalMinutes": 30,
            "enabled": true,
            "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-01T00:00:00Z"
          }
        ]
        """
        try Data(legacyJSON.utf8).write(to: url)

        let store = AutomationStore(url: url)
        let list = store.list()
        XCTAssertEqual(list.count, 1)
        XCTAssertNil(list[0].sessionMode)
        XCTAssertEqual(list[0].effectiveSessionMode, "fresh")
        XCTAssertNil(list[0].lastSessionID)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(siblings.contains { $0.contains("corrupt") })
    }

    func testSessionModeAndLastSessionIDPersistenceAndClearing() throws {
        let url = tmpURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let store = AutomationStore(url: url)
        let created = store.create(
            repoPath: "/repo/a", workspaceID: nil, agent: "claude", prompt: "reuse",
            intervalMinutes: 60,
            options: AutomationOptions(sessionMode: "reuse")
        )
        XCTAssertEqual(created.sessionMode, "reuse")
        XCTAssertEqual(created.effectiveSessionMode, "reuse")
        XCTAssertNil(created.lastSessionID)

        let recorded = try XCTUnwrap(store.recordSessionID(id: created.id, sessionID: "abc-123"))
        XCTAssertEqual(recorded.lastSessionID, "abc-123")

        // Reopen from disk
        let reopened = AutomationStore(url: url)
        let fetched = try XCTUnwrap(reopened.get(id: created.id))
        XCTAssertEqual(fetched.sessionMode, "reuse")
        XCTAssertEqual(fetched.lastSessionID, "abc-123")

        // Changing agent clears lastSessionID
        let agentChanged = try XCTUnwrap(reopened.update(id: created.id, repoPath: nil, agent: "codex", prompt: nil, intervalMinutes: nil))
        XCTAssertNil(agentChanged.lastSessionID)

        _ = reopened.recordSessionID(id: created.id, sessionID: "def-456")
        // Changing repoPath clears lastSessionID
        let repoChanged = try XCTUnwrap(reopened.update(id: created.id, repoPath: "/repo/b", agent: nil, prompt: nil, intervalMinutes: nil))
        XCTAssertNil(repoChanged.lastSessionID)

        // Empty sessionMode clears to nil (effective fresh)
        let cleared = try XCTUnwrap(reopened.update(
            id: created.id, repoPath: nil, agent: nil, prompt: nil, intervalMinutes: nil,
            options: AutomationOptions(sessionMode: "")
        ))
        XCTAssertNil(cleared.sessionMode)
        XCTAssertEqual(cleared.effectiveSessionMode, "fresh")
    }
}
