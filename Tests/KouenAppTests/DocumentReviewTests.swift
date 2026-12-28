import AppKit
import Foundation
import KouenIPC
@testable import KouenApp
import XCTest

@MainActor
final class DocumentReviewTests: XCTestCase {
    func testNoteMatchesExactMovedAndRenderedMarkdownText() {
        let doc = """
        # Plan

        Intro line.

        ## Phase 2
        Update the **bold** rule and [link](https://example.com/spec) now.
        """

        let exact = DocumentReviewNote(filePath: "/vault/plan.md", quote: "Intro line.", body: "Clarify")
        XCTAssertEqual(exact.matchLine(in: doc), 3)

        let moved = DocumentReviewNote(filePath: "/vault/plan.md", quote: "Intro line.", line: 10, body: "Moved")
        XCTAssertEqual(moved.matchLine(in: doc), 3)

        // Rendered preview selection omits Markdown formatting markers (`**`, `[...](url)`).
        let rendered = DocumentReviewNote(
            filePath: "/vault/plan.md",
            quote: "Update the bold rule and link now.",
            heading: "Phase 2",
            body: "Tighten scope"
        )
        XCTAssertEqual(rendered.matchLine(in: doc), 6)

        let general = DocumentReviewNote(filePath: "/vault/plan.md", quote: "", body: "Looks good overall")
        XCTAssertTrue(general.isMatched(in: ""))
        XCTAssertNil(general.matchLine(in: doc))
    }

    func testAmbiguousQuoteUsesSavedLineOrRequiresReattach() {
        let doc = """
        repeat me
        middle
        repeat me
        """

        let anchored = DocumentReviewNote(filePath: "/vault/plan.md", quote: "repeat me", line: 3, body: "Second one")
        XCTAssertEqual(anchored.matchLine(in: doc), 3)

        let unanchored = DocumentReviewNote(filePath: "/vault/plan.md", quote: "repeat me", line: nil, body: "Which one?")
        XCTAssertNil(unanchored.matchLine(in: doc))
        XCTAssertFalse(unanchored.isMatched(in: doc))
    }

    func testSendBlocksDirtyFileUnmatchedNotesAndUnavailableTargets() async {
        let target = UUID()
        let filePath = "/Users/me/unified-memory-vault/memory-vault/app/plans/design.md"
        let doc = "# Design\nKeep this line."
        let draft = DocumentReviewDraft()
        draft.notes = [
            DocumentReviewNote(filePath: filePath, quote: "Keep this line.", heading: "Design", line: 2, body: "Split step")
        ]

        let dirty = await draft.send(
            filePath: filePath,
            to: target,
            allowed: [target],
            currentText: doc,
            isDirty: true
        ) { _, _ in
            XCTFail("Dirty file must not deliver comments")
            return true
        }
        XCTAssertEqual(dirty, .dirtyFile)

        let stale = await draft.send(
            filePath: filePath,
            to: target,
            allowed: [target],
            currentText: "# Design\nLine changed.",
            isDirty: false
        ) { _, _ in
            XCTFail("Unmatched comment must block delivery")
            return true
        }
        XCTAssertEqual(stale, .needsReattachment(draft.notes))

        let denied = await draft.send(
            filePath: filePath,
            to: target,
            allowed: [],
            currentText: doc,
            isDirty: false
        ) { _, _ in
            XCTFail("Unavailable target must block delivery")
            return true
        }
        XCTAssertEqual(denied, .unavailable)
    }

    func testSendDeliversSanitizedQuotedPromptAndKeepsNotesOpen() async {
        let target = UUID()
        let filePath = "/vault/plans/phase2.md"
        let doc = "# Phase 2\nDraft contract\nDone"
        let draft = DocumentReviewDraft()
        let resolvedNote = DocumentReviewNote(
            filePath: filePath,
            quote: "Missing old line",
            body: "Already fixed",
            resolved: true
        )
        draft.notes = [
            DocumentReviewNote(
                filePath: filePath,
                quote: "Draft contract",
                heading: "Phase 2",
                body: "Add error case\u{07}"
            ),
            resolvedNote,
        ]

        var captured: String?
        let result = await draft.send(
            filePath: filePath,
            to: target,
            allowed: [target],
            currentText: doc,
            isDirty: false
        ) { id, prompt in
            XCTAssertEqual(id, target)
            captured = prompt
            return true
        }

        XCTAssertEqual(result, .sent)
        XCTAssertEqual(draft.notes.count, 2)
        XCTAssertFalse(draft.notes[0].resolved, "Sent notes stay open until user resolves them")
        let prompt = try? XCTUnwrap(captured)
        XCTAssertTrue(prompt?.contains(filePath) == true)
        XCTAssertTrue(prompt?.contains("section \"Phase 2\", line 2") == true)
        XCTAssertTrue(prompt?.contains("> Draft contract") == true)
        XCTAssertTrue(prompt?.contains("Comment: Add error case") == true)
        XCTAssertFalse(prompt?.contains("\u{07}") == true)
        XCTAssertFalse(prompt?.contains("Already fixed") == true)

        let failed = await draft.send(
            filePath: filePath,
            to: target,
            allowed: [target],
            currentText: doc,
            isDirty: false
        ) { _, _ in false }
        XCTAssertEqual(failed, .deliveryFailed)
        XCTAssertEqual(draft.notes.count, 2)
    }

    func testFormatPromptTruncatesOversizedPayload() {
        let huge = DocumentReviewNote(
            filePath: "/vault/plan.md",
            quote: String(repeating: "a", count: 800),
            body: String(repeating: "b", count: 800)
        )
        let prompt = DocumentReviewDraft.formatPrompt(
            filePath: "/vault/plan.md",
            entries: [(huge, 1)],
            maxBytes: 400
        )
        XCTAssertTrue(prompt.hasSuffix("[Remaining comments omitted due to size.]"))
        XCTAssertLessThanOrEqual(prompt.utf8.count, 450)
    }

    func testTargetResolverPrioritizesActiveTabAndIncludesCrossRepoIdleAgents() {
        let activeSurface = PaneSurface(title: "claude", cwd: "/repo/app", label: "Main")
        let busySurface = PaneSurface(title: "codex", cwd: "/repo/app", label: "Busy")
        let otherSurface = PaneSurface(title: "agy", cwd: "/repo/other", label: "Helper")

        let activeTab = Tab(
            title: "App",
            cwd: "/repo/app",
            rootPane: .branch(
                direction: .horizontal,
                ratio: 0.5,
                first: .leaf(PaneLeaf(surfaceID: activeSurface.id, surfaces: [activeSurface])),
                second: .leaf(PaneLeaf(surfaceID: busySurface.id, surfaces: [busySurface]))
            ),
            paneAgents: [
                activeSurface.id.uuidString: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 101, activity: .idle),
                busySurface.id.uuidString: AgentSnapshot(kind: .codex, executable: "codex", pid: 102, activity: .working),
            ]
        )
        let otherTab = Tab(
            title: "Docs",
            cwd: "/repo/other",
            rootPane: .leaf(PaneLeaf(surfaceID: otherSurface.id, surfaces: [otherSurface])),
            paneAgents: [
                otherSurface.id.uuidString: AgentSnapshot(kind: .antigravity, executable: "agy", pid: 201, activity: .idle)
            ]
        )
        let session = SessionGroup(name: "Work", tabs: [otherTab, activeTab], activeTabID: activeTab.id)
        let workspace = Workspace(name: "Dev", sessions: [session], activeSessionID: session.id)

        let targets = DocumentReviewTargetResolver.targets(in: workspace, activeTabID: activeTab.id)
        XCTAssertEqual(targets.map(\.id), [activeSurface.id, otherSurface.id])
        XCTAssertTrue(targets[0].title.hasPrefix("Active Tab · Main"))
        XCTAssertTrue(targets[1].title.contains("Docs · Helper"))
        XCTAssertTrue(targets[1].title.hasSuffix("other"))
    }

    func testCoordinatorPrunesClosedTabDocumentReviewDrafts() {
        let container = NSView()
        let terminal = NSView()
        let divider = NSView()
        let coordinator = FilePreviewCoordinator(containerView: container, terminalHost: terminal, tabBarDivider: divider)
        let liveTab = UUID().uuidString
        let closedTab = UUID().uuidString
        let path = "/vault/plans/p1.md"

        let kept = coordinator.documentReviewDraft(forTabID: liveTab, filePath: path)
        let dropped = coordinator.documentReviewDraft(forTabID: closedTab, filePath: path)
        let alias = coordinator.documentReviewDraft(forTabID: liveTab, filePath: "/vault/plans/../plans/p1.md")
        XCTAssertTrue(kept === alias)

        coordinator.pruneFileTabManagers(keepingTabIDs: Set([liveTab]))

        XCTAssertTrue(coordinator.documentReviewDraft(forTabID: liveTab, filePath: path) === kept)
        XCTAssertFalse(coordinator.documentReviewDraft(forTabID: closedTab, filePath: path) === dropped)
        withExtendedLifetime((container, terminal, divider)) {}
    }

    func testReattachUpdatesNoteAnchorAndClearsComposingState() {
        let draft = DocumentReviewDraft()
        let original = DocumentReviewNote(filePath: "/vault/plan.md", quote: "old line", line: 1, body: "Fix wording")
        draft.notes = [original]
        draft.beginReattach(noteID: original.id)
        XCTAssertTrue(draft.isComposing)

        draft.applyReattach(
            selection: DocumentReviewSelection(quote: "new wording", heading: "Phase 3"),
            currentText: "# Phase 3\n\nnew wording here"
        )
        XCTAssertFalse(draft.isComposing)
        XCTAssertEqual(draft.notes[0].quote, "new wording")
        XCTAssertEqual(draft.notes[0].heading, "Phase 3")
        XCTAssertEqual(draft.notes[0].line, 3)
    }
}
