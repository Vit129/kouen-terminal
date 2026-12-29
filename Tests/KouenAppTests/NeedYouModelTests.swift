import XCTest
import KouenCore
import KouenIPC
@testable import KouenApp

@MainActor
final class NeedYouModelTests: XCTestCase {
    private static let claudePrompt = """
    ──────────────
    Bash command
      git status
    Do you want to proceed?
    ❯ 1. Yes
      2. Yes, and don't ask again for git status
      3. No
    Esc to cancel
    """

    private static let changedClaudePrompt = """
    ──────────────
    Bash command
      rm -rf build
    Do you want to proceed?
    ❯ 1. Yes
      2. Yes, and don't ask again for rm
      3. No
    Esc to cancel
    """

    private func makeSnapshot(
        surfaceID: SurfaceID = SurfaceID(),
        kind: AgentKind = .claudeCode,
        status: TabStatus = .waiting,
        notificationText: String? = "Needs approval"
    ) -> SessionSnapshot {
        let leaf = PaneLeaf(
            id: UUID(),
            surfaceID: surfaceID,
            surfaces: [PaneSurface(id: surfaceID, title: "Shell")],
            activeSurfaceID: surfaceID
        )
        let tab = KouenIPC.Tab(
            id: UUID(),
            title: "Task tab",
            cwd: "/tmp/demo",
            gitBranch: "main",
            notificationText: notificationText,
            status: status,
            rootPane: .leaf(leaf),
            agent: AgentSnapshot(kind: kind, executable: kind.rawValue, pid: 10, activity: .awaiting, lastActivityAt: Date(timeIntervalSince1970: 100))
        )
        let session = SessionGroup(id: UUID(), tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "W", sessions: [session], activeSessionID: session.id)
        return SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id)
    }

    // Behaviour 3: screen is read when popover opens and when an entry changes, never while closed
    func testReadsScreenOnPopoverOpenAndEntryChangeOnly() async {
        let surfaceID = SurfaceID()
        var readCount = 0
        let model = NeedYouModel(
            readScreen: { _ in
                readCount += 1
                return Self.claudePrompt
            },
            sendData: { _, _, _ in true },
            openTerminal: { _ in },
            nameForTab: { SessionName(title: $0.title, subtitle: "demo ⎇ main") }
        )

        var snapshot = makeSnapshot(surfaceID: surfaceID)
        model.update(from: snapshot)
        XCTAssertEqual(readCount, 0, "Closed popover must not read screens")

        model.setPopoverPresented(true)
        await model.loadScreen(for: model.items[0])
        XCTAssertGreaterThanOrEqual(readCount, 1)
        let afterOpen = readCount

        // Identical update must not trigger another read.
        model.update(from: snapshot)
        XCTAssertEqual(readCount, afterOpen)

        // Changing notificationText marks entry changed and refreshes it while popover is open.
        var didChange = false
        let changed = expectation(description: "re-read after entry change")
        let model2 = NeedYouModel(
            readScreen: { _ in
                if didChange {
                    didChange = false
                    changed.fulfill()
                }
                return Self.claudePrompt
            },
            sendData: { _, _, _ in true },
            openTerminal: { _ in },
            nameForTab: { SessionName(title: $0.title, subtitle: "demo ⎇ main") }
        )
        model2.update(from: snapshot)
        model2.setPopoverPresented(true)
        await model2.loadScreen(for: model2.items[0])
        didChange = true
        snapshot.workspaces[0].sessions[0].tabs[0].notificationText = "Updated prompt"
        model2.update(from: snapshot)
        await fulfillment(of: [changed], timeout: 1.0)
    }

    // Behaviour 5: Allow sends "\r", Deny sends 0x1B, both with origin .human to the exact surface
    func testAllowAndDenySendExactBytesWithHumanOrigin() async {
        let surfaceID = SurfaceID()
        var sent: [(SurfaceID, Data, WriteOrigin)] = []
        let model = NeedYouModel(
            readScreen: { _ in Self.claudePrompt },
            sendData: { sid, data, origin in
                sent.append((sid, data, origin))
                return true
            },
            openTerminal: { _ in },
            nameForTab: { SessionName(title: $0.title, subtitle: nil) }
        )

        model.update(from: makeSnapshot(surfaceID: surfaceID))
        let item = model.items[0]

        await model.loadScreen(for: item)
        XCTAssertNotNil(model.state(for: item).prompt)
        await model.respond(to: item, allow: true)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].0, surfaceID)
        XCTAssertEqual(sent[0].1, Data("\r".utf8))
        XCTAssertEqual(sent[0].2, .human)

        await model.loadScreen(for: item)
        await model.respond(to: item, allow: false)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[1].0, surfaceID)
        XCTAssertEqual(sent[1].1, Data([0x1B]))
        XCTAssertEqual(sent[1].2, .human)
    }

    // Behaviour 6: changed prompt sends nothing and shows warning message
    func testChangedPromptBeforeSendAbortsAndShowsNotice() async {
        let surfaceID = SurfaceID()
        var screen = Self.claudePrompt
        var sentCount = 0
        let model = NeedYouModel(
            readScreen: { _ in screen },
            sendData: { _, _, _ in
                sentCount += 1
                return true
            },
            openTerminal: { _ in },
            nameForTab: { SessionName(title: $0.title, subtitle: nil) }
        )

        model.update(from: makeSnapshot(surfaceID: surfaceID))
        let item = model.items[0]
        await model.loadScreen(for: item)

        // Prompt mutates right before user clicks Allow.
        screen = Self.changedClaudePrompt
        await model.respond(to: item, allow: true)

        XCTAssertEqual(sentCount, 0)
        XCTAssertNil(model.state(for: item).prompt)
        XCTAssertEqual(model.state(for: item).notice, "This prompt changed. Open the terminal to answer.")
    }

    // Behaviour 6: double-click sends at most one key
    func testDoubleClickSendsAtMostOneKey() async {
        let surfaceID = SurfaceID()
        var sentCount = 0
        var readContinuation: CheckedContinuation<String?, Never>?
        var readCalls = 0

        let model = NeedYouModel(
            readScreen: { _ in
                readCalls += 1
                if readCalls == 1 {
                    return Self.claudePrompt
                }
                return await withCheckedContinuation { continuation in
                    readContinuation = continuation
                }
            },
            sendData: { _, _, _ in
                sentCount += 1
                return true
            },
            openTerminal: { _ in },
            nameForTab: { SessionName(title: $0.title, subtitle: nil) }
        )

        model.update(from: makeSnapshot(surfaceID: surfaceID))
        let item = model.items[0]
        await model.loadScreen(for: item)

        let first = Task { @MainActor in
            await model.respond(to: item, allow: true)
        }
        await Task.yield()
        let second = Task { @MainActor in
            await model.respond(to: item, allow: true)
        }
        await Task.yield()

        readContinuation?.resume(returning: Self.claudePrompt)
        await first.value
        await second.value

        XCTAssertEqual(sentCount, 1)
    }

    // Behaviour 7: Open terminal closes popover and invokes open closure for that item
    func testOpenTerminalClosesPopoverAndCallsHandler() {
        var opened: [NeedYouItem] = []
        let model = NeedYouModel(
            readScreen: { _ in nil },
            sendData: { _, _, _ in true },
            openTerminal: { opened.append($0) },
            nameForTab: { SessionName(title: $0.title, subtitle: nil) }
        )

        model.update(from: makeSnapshot())
        let item = model.items[0]
        model.isPopoverPresented = true

        model.open(item)

        XCTAssertFalse(model.isPopoverPresented)
        XCTAssertEqual(opened, [item])
    }

    // The title bar keeps the button at 0, so the panel can be open with nothing in it.
    func testPanelOpenedWhileEmptyStaysOpenAndClosesAfterTheLastAnswer() {
        let model = NeedYouModel(readScreen: { _ in nil }, sendData: { _, _, _ in true }, openTerminal: { _ in },
                                 nameForTab: { SessionName(title: $0.title, subtitle: nil) })
        model.setPopoverPresented(true)
        model.update(from: SessionSnapshot(workspaces: []))
        XCTAssertTrue(model.isPopoverPresented)

        model.update(from: makeSnapshot())
        XCTAssertFalse(model.items.isEmpty)
        model.update(from: SessionSnapshot(workspaces: []))
        XCTAssertFalse(model.isPopoverPresented)
    }

    // Behaviour 8: unreadable screen shows unreadable state and no Allow/Deny prompt
    func testUnreadableScreenShowsUnreadableStateWithoutPrompt() async {
        let model = NeedYouModel(
            readScreen: { _ in nil },
            sendData: { _, _, _ in true },
            openTerminal: { _ in },
            nameForTab: { SessionName(title: $0.title, subtitle: nil) }
        )

        model.update(from: makeSnapshot(notificationText: "Build error"))
        let item = model.items[0]
        await model.loadScreen(for: item)

        let state = model.state(for: item)
        XCTAssertEqual(state.loadState, .unreadable)
        XCTAssertNil(state.prompt)
        XCTAssertTrue(state.screenLines.isEmpty)
        XCTAssertEqual(item.notificationText, "Build error")
    }
}
