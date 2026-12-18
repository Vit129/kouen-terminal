import XCTest

/// Screen Object encapsulating Settings window open, verification, and close interactions.
@MainActor
final class SettingsScreen {
    private let app: XCUIApplication

    init(app: XCUIApplication) {
        self.app = app
    }

    private var settingsWindow: XCUIElement {
        app.windows[WindowTestConfig.WindowTitle.settings].firstMatch
    }

    private var showMenuBarIconToggle: XCUIElement {
        settingsWindow
            .descendants(matching: .any)
            .matching(identifier: WindowTestConfig.Identifier.settingsShowMenuBarIcon)
            .firstMatch
    }

    var isOpen: Bool {
        settingsWindow.exists
    }

    func open() {
        app.activate()
        app.typeKey(",", modifierFlags: .command)
    }

    func close() {
        app.typeKey("w", modifierFlags: .command)
    }

    func waitForOpen() -> Bool {
        settingsWindow.waitForExistence(timeout: WindowTestConfig.Timeout.element)
            && showMenuBarIconToggle.waitForExistence(timeout: WindowTestConfig.Timeout.element)
    }

    func waitForClosed() -> XCTWaiter.Result {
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
