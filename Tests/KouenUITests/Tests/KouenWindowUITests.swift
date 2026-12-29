import XCTest

@MainActor
final class KouenWindowUITests: XCTestCase {
    private var app: XCUIApplication!
    private var isolatedHomeURL: URL!
    private var mainWindow: MainWindowScreen!
    private var commandPalette: CommandPaletteScreen!
    private var settings: SettingsScreen!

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
        commandPalette = CommandPaletteScreen(app: app)
        settings = SettingsScreen(app: app)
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

    func test_FE_IT_Success_cleanLaunchShowsMainWindow() throws {
        XCTAssertTrue(mainWindow.waitForReady(), "Main window and sidebar toggle should be ready after clean launch")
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

    func test_FE_IT_Success_commandPaletteOpensAndDismisses() throws {
        commandPalette.open()
        XCTAssertTrue(
            commandPalette.waitForOpen(),
            "Cmd+P should open the Command Palette search field"
        )

        commandPalette.dismiss()
        XCTAssertEqual(
            commandPalette.waitForDismissed(),
            .completed,
            "Escape should dismiss the Command Palette overlay"
        )
        XCTAssertTrue(mainWindow.waitForReady(), "Main window should remain ready after dismissing Command Palette")
    }

    func test_FE_IT_Success_settingsWindowOpensAndCloses() throws {
        settings.open()
        XCTAssertTrue(
            settings.waitForOpen(),
            "Cmd+, should open the Settings window on the Appearance page"
        )

        settings.close()
        XCTAssertEqual(
            settings.waitForClosed(),
            .completed,
            "Cmd+W should close the Settings window"
        )
        XCTAssertTrue(mainWindow.waitForReady(), "Main window should remain ready after closing Settings")
    }
}
