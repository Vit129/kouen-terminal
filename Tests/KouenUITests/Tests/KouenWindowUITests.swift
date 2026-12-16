import XCTest

@MainActor
final class KouenWindowUITests: XCTestCase {
    private var app: XCUIApplication!
    private var isolatedHomeURL: URL!
    private var mainWindow: MainWindowScreen!
    private var tabBar: TabBarScreen!

    override func setUpWithError() throws {
        continueAfterFailure = false

        let shortID = String(UUID().uuidString.prefix(8))
        isolatedHomeURL = URL(
            fileURLWithPath: "/tmp/\(WindowTestConfig.isolatedHomePrefix)-\(shortID)",
            isDirectory: true
        )

        app = XCUIApplication()
        app.launchArguments += [WindowTestConfig.onboardingShownArgument, WindowTestConfig.onboardingShownValue]
        app.launchEnvironment["KOUEN_HOME"] = isolatedHomeURL.path
        app.launch()

        mainWindow = MainWindowScreen(app: app)
        tabBar = TabBarScreen(app: app)
        XCTAssertTrue(mainWindow.waitForReady(), "Main Kouen window should appear on launch")
    }

    override func tearDownWithError() throws {
        if let app, app.state != .notRunning {
            app.terminate()
        }
        if let isolatedHomeURL {
            try? FileManager.default.removeItem(at: isolatedHomeURL)
        }
    }

    func test_FE_IT_Success_cmdBackslashTogglesSidebar() throws {
        let initiallyVisible = mainWindow.isSidebarVisible

        mainWindow.toggleSidebar()
        XCTAssertEqual(
            mainWindow.waitForSidebarVisibility(!initiallyVisible),
            .completed,
            "Toggle sidebar should change visibility from \(initiallyVisible) to \(!initiallyVisible)"
        )

        mainWindow.toggleSidebar()
        XCTAssertEqual(
            mainWindow.waitForSidebarVisibility(initiallyVisible),
            .completed,
            "Second toggle sidebar should restore visibility to \(initiallyVisible)"
        )
    }

    func test_FE_IT_Success_tabSwitchCreatesAndSelectsTabs() throws {
        XCTAssertTrue(tabBar.waitForReady(), "Tab bar and initial tab item should exist")
        let initialCount = tabBar.tabCount

        tabBar.clickNewTab()
        XCTAssertEqual(
            tabBar.waitForTabCount(initialCount + 1),
            .completed,
            "Clicking + should create a new tab"
        )

        tabBar.selectTab(at: 0)
        XCTAssertEqual(
            tabBar.waitForTabSelected(at: 0),
            .completed,
            "Clicking first tab should mark it selected"
        )

        tabBar.selectTab(at: initialCount)
        XCTAssertEqual(
            tabBar.waitForTabSelected(at: initialCount),
            .completed,
            "Clicking second tab should mark it selected"
        )
    }
}
