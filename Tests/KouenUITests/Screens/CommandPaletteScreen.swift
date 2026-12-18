import XCTest

/// Screen Object encapsulating Command Palette overlay open, query, and dismiss interactions.
@MainActor
final class CommandPaletteScreen {
    private let app: XCUIApplication

    init(app: XCUIApplication) {
        self.app = app
    }

    private var searchField: XCUIElement {
        app.textFields[WindowTestConfig.Identifier.commandPaletteSearchField].firstMatch
    }

    var isOpen: Bool {
        searchField.exists
    }

    func open() {
        app.activate()
        app.typeKey("p", modifierFlags: .command)
    }

    func dismiss() {
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
    }

    func waitForOpen() -> Bool {
        searchField.waitForExistence(timeout: WindowTestConfig.Timeout.element)
    }

    func waitForDismissed() -> XCTWaiter.Result {
        let predicate = NSPredicate { [weak self] _, _ in
            guard let self else { return false }
            return MainActor.assumeIsolated { !self.isOpen }
        }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)],
            timeout: WindowTestConfig.Timeout.transition
        )
    }
}
