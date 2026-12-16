import XCTest

/// Screen Object encapsulating tab bar locators and tab-switching actions.
@MainActor
final class TabBarScreen {
    private let app: XCUIApplication

    init(app: XCUIApplication) {
        self.app = app
    }

    private var newTabButton: XCUIElement {
        app.buttons[WindowTestConfig.Identifier.newTabButton].firstMatch
    }

    private var tabItems: XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: WindowTestConfig.Identifier.tabItem)
    }

    var tabCount: Int {
        tabItems.count
    }

    func waitForReady() -> Bool {
        newTabButton.waitForExistence(timeout: WindowTestConfig.Timeout.element)
            && tabItems.firstMatch.waitForExistence(timeout: WindowTestConfig.Timeout.element)
    }

    func clickNewTab() {
        newTabButton.click()
    }

    func waitForTabCount(_ expected: Int) -> XCTWaiter.Result {
        let predicate = NSPredicate { [weak self] _, _ in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.tabCount == expected }
        }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)],
            timeout: WindowTestConfig.Timeout.transition
        )
    }

    func selectTab(at index: Int) {
        tabItems.element(boundBy: index).click()
    }

    func waitForTabSelected(at index: Int) -> XCTWaiter.Result {
        let tab = tabItems.element(boundBy: index)
        let predicate = NSPredicate { _, _ in
            MainActor.assumeIsolated { tab.isSelected }
        }
        return XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)],
            timeout: WindowTestConfig.Timeout.transition
        )
    }
}
