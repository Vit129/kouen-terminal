import AppKit
import KouenIPC
import XCTest
@testable import KouenApp
@testable import KouenCore

/// The terminal below stays alive, so no key typed while a conversation is on screen may reach it.
@MainActor
final class PhoneJobPresenterTests: XCTestCase {
    private final class Terminal: NSView { override var acceptsFirstResponder: Bool { true } }

    private var window: NSWindow!
    private let terminals = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    private let terminal = Terminal(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    private let presenter = PhoneJobPresenter()
    private var closed = 0

    override func setUp() async throws {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        terminals.addSubview(terminal)
        window.contentView?.addSubview(terminals)
        window.makeFirstResponder(terminal)
    }

    override func tearDown() async throws {
        presenter.close()
        window.close()
    }

    private func show(_ id: String) {
        presenter.show(
            PhoneJob(id: id, agent: .claudeCode, hostPID: 1, title: "t", projectPath: "/w", isWorking: false, updatedAt: nil),
            over: terminals, onContinue: { _ in }, onOpenFile: { _ in }, onClose: { [unowned self] in closed += 1 })
    }

    private var isTerminalFocused: Bool { window.firstResponder === terminal }

    // [PJ-25][FE-UT]
    func testTheConversationTakesTheKeyboardFromTheTerminal() {
        show("a")
        XCTAssertEqual(presenter.shownJobID, "a")
        XCTAssertFalse(isTerminalFocused)
        XCTAssertEqual((window.firstResponder as? NSView)?.isDescendant(of: terminals), false)
        XCTAssertEqual(closed, 0)
    }

    // [PJ-26][FE-UT]
    func testItClosesWhenATerminalGetsTheKeyboardBack() {
        show("a")
        window.makeFirstResponder(terminal)
        XCTAssertNil(presenter.shownJobID)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(terminals.superview?.subviews, [terminals])
    }

    // [PJ-27][FE-UT]
    func testAnotherJobReplacesItAndTheSameOneStays() {
        show("a")
        show("a")
        XCTAssertEqual(closed, 0)
        show("b")
        XCTAssertEqual(presenter.shownJobID, "b")
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(terminals.superview?.subviews.count, 2)
    }

    // [PJ-28][FE-UT]
    func testEscapeClosesIt() throws {
        show("a")
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        window.firstResponder?.keyDown(with: escape)
        XCTAssertNil(presenter.shownJobID)
    }
}
