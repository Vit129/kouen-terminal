import Foundation

/// Pure test configuration & accessibility identifier constants for Kouen UI tests.
/// Zero `XCUIElement` queries and zero assertions (mirrors `shared-fixtures/` in dev-qa-pattern).
enum WindowTestConfig {
    static let onboardingShownArgument = "-KouenOnboardingShown_v1"
    static let onboardingShownValue = "YES"
    static let isolatedHomePrefix = "kui"

    enum Timeout {
        static let launch: TimeInterval = 15
        static let element: TimeInterval = 10
        static let transition: TimeInterval = 5
    }

    enum WindowTitle {
        static let settings = "Settings"
    }

    enum Identifier {
        static let toggleSidebarButton = "btn_toggleSidebar_mainWindow"
        static let sidebarTabs = "tab_sidebarTabs_sidebar"
        static let newTabButton = "btn_newTab_tabBar"
        static let tabItem = "tab_item_tabBar"
        static let commandPaletteSearchField = "field_search_commandPalette"
        static let settingsShowMenuBarIcon = "chk_showMenuBarIcon_appearancePage"
    }
}
