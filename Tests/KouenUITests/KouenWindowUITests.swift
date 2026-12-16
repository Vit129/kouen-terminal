import XCTest

@MainActor
final class KouenWindowUITests: XCTestCase {
    private var app: XCUIApplication!
    private var isolatedHomeURL: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false

        let shortID = String(UUID().uuidString.prefix(8))
        isolatedHomeURL = URL(fileURLWithPath: "/tmp/kui-\(shortID)", isDirectory: true)

        app = XCUIApplication()
        app.launchArguments += ["-KouenOnboardingShown_v1", "YES"]
        app.launchEnvironment["KOUEN_HOME"] = isolatedHomeURL.path
        app.launch()

        let mainWindow = app.windows.firstMatch
        XCTAssertTrue(mainWindow.waitForExistence(timeout: 15), "Main Kouen window should appear on launch")
    }

    override func tearDownWithError() throws {
        if let app, app.state != .notRunning {
            app.terminate()
        }
        if let isolatedHomeURL {
            try? FileManager.default.removeItem(at: isolatedHomeURL)
        }
    }

    func testCmdBackslashTogglesSidebar() throws {
        let mainWindow = app.windows.firstMatch
        let toggleButton = app.buttons["btn_toggleSidebar_mainWindow"].firstMatch
        XCTAssertTrue(toggleButton.waitForExistence(timeout: 10), "Sidebar toggle button should exist")

        let sidebarTabs = app.descendants(matching: .any).matching(identifier: "tab_sidebarTabs_sidebar").firstMatch
        let initiallyVisible = sidebarTabs.exists && sidebarTabs.isHittable

        app.activate()
        mainWindow.typeKey("\\", modifierFlags: .command)

        let toggledPredicate = NSPredicate { _, _ in
            let visibleNow = sidebarTabs.exists && sidebarTabs.isHittable
            return visibleNow != initiallyVisible
        }
        let firstExpectation = XCTNSPredicateExpectation(predicate: toggledPredicate, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [firstExpectation], timeout: 5),
            .completed,
            "Cmd+\\ should toggle sidebar visibility from \(initiallyVisible) to \(!initiallyVisible)"
        )

        mainWindow.typeKey("\\", modifierFlags: .command)

        let restoredPredicate = NSPredicate { _, _ in
            let visibleNow = sidebarTabs.exists && sidebarTabs.isHittable
            return visibleNow == initiallyVisible
        }
        let secondExpectation = XCTNSPredicateExpectation(predicate: restoredPredicate, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [secondExpectation], timeout: 5),
            .completed,
            "Second Cmd+\\ should restore sidebar visibility to \(initiallyVisible)"
        )
    }

    func testTabSwitchCreatesAndSelectsTabs() throws {
        let newTabButton = app.buttons["btn_newTab_tabBar"].firstMatch
        XCTAssertTrue(newTabButton.waitForExistence(timeout: 10), "New tab button should exist in tab bar")

        let tabItems = app.descendants(matching: .any).matching(identifier: "tab_item_tabBar")
        XCTAssertTrue(tabItems.firstMatch.waitForExistence(timeout: 10), "At least one tab item should exist")
        let initialCount = tabItems.count

        newTabButton.click()

        let createdPredicate = NSPredicate { _, _ in
            tabItems.count == initialCount + 1
        }
        let createdExpectation = XCTNSPredicateExpectation(predicate: createdPredicate, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [createdExpectation], timeout: 5),
            .completed,
            "Clicking + should create a new tab"
        )

        let firstTab = tabItems.element(boundBy: 0)
        let secondTab = tabItems.element(boundBy: initialCount)

        firstTab.click()
        let firstSelected = NSPredicate { _, _ in
            firstTab.isSelected
        }
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: firstSelected, object: nil)], timeout: 5),
            .completed,
            "Clicking first tab should mark it selected"
        )

        secondTab.click()
        let secondSelected = NSPredicate { _, _ in
            secondTab.isSelected
        }
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: secondSelected, object: nil)], timeout: 5),
            .completed,
            "Clicking second tab should mark it selected"
        )
    }
}
