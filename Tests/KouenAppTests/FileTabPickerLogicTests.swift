import XCTest
@testable import KouenApp

final class FileTabPickerLogicTests: XCTestCase {
    func testDropdownThresholdForCountAndWidth() {
        XCTAssertFalse(FileTabPickerLogic.usesDropdown(tabCount: 5, availableWidth: 420))
        XCTAssertFalse(FileTabPickerLogic.usesDropdown(tabCount: 1, availableWidth: 600))
        XCTAssertTrue(FileTabPickerLogic.usesDropdown(tabCount: 6, availableWidth: 800))
        XCTAssertTrue(FileTabPickerLogic.usesDropdown(tabCount: 2, availableWidth: 419))
    }

    func testUniqueNamesStayBareAndDuplicatesIncludeFolder() {
        let idA = UUID()
        let idB = UUID()
        let idC = UUID()
        let items = FileTabPickerLogic.makeItems(
            tabs: [
                FileTabPickerInput(id: idA, path: "/repo/Sources/App.swift", isDirty: false),
                FileTabPickerInput(id: idB, path: "/repo/web/index.ts", isDirty: true),
                FileTabPickerInput(id: idC, path: "/repo/api/index.ts", isDirty: false),
            ],
            activeID: idB
        )

        XCTAssertEqual(items.map(\.displayTitle), ["App.swift", "web/index.ts", "api/index.ts"])
        XCTAssertEqual(items.map(\.isDirty), [false, true, false])
        XCTAssertEqual(items.map(\.isActive), [false, true, false])
    }

    func testDuplicatesWithSameImmediateFolderExpandToGrandparent() {
        let idA = UUID()
        let idB = UUID()
        let items = FileTabPickerLogic.makeItems(
            tabs: [
                FileTabPickerInput(id: idA, path: "/repo/app/src/index.ts", isDirty: false),
                FileTabPickerInput(id: idB, path: "/repo/web/src/index.ts", isDirty: false),
            ],
            activeID: idA
        )

        XCTAssertEqual(items.map(\.displayTitle), ["app/src/index.ts", "web/src/index.ts"])
    }
}
