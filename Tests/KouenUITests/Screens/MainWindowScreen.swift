import XCTest

/// Screen Object encapsulating main window & sidebar interactions.
@MainActor
final class MainWindowScreen {
    private let app: XCUIApplication

    init(app: XCUIApplication) {
        self.app = app
    }

    private var mainWindow: XCUIElement {
        app.windows.firstMatch
    }

    private var toggleSidebarButton: XCUIElement {
        app.buttons[WindowTestConfig.Identifier.toggleSidebarButton].firstMatch
    }

    private var sidebarAddProject: XCUIElement {
        app.descendants(matching: .any)
            .matching(identifier: WindowTestConfig.Identifier.sidebarAddProject)
            .firstMatch
    }

    var isSidebarVisible: Bool {
        sidebarAddProject.exists && sidebarAddProject.isHittable
    }

    func waitForReady() -> Bool {
        mainWindow.waitForExistence(timeout: WindowTestConfig.Timeout.launch)
            && toggleSidebarButton.waitForExistence(timeout: WindowTestConfig.Timeout.element)
    }

    func toggleSidebar() {
        app.activate()
        toggleSidebarButton.click()
    }

    func waitForSidebarVisibility(_ expected: Bool) -> XCTWaiter.Result {
        let predicate = NSPredicate { [weak self] _, _ in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.isSidebarVisible == expected }
        }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)],
            timeout: WindowTestConfig.Timeout.transition
        )
    }
}
