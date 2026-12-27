import XCTest
@testable import KouenCore

final class DelimitedTextParserTests: XCTestCase {
    private func csv(_ text: String) -> DelimitedTable { DelimitedTextParser.parse(text, fileExtension: "csv") }

    // TC-1001
    func testQuotedFieldsKeepDelimitersNewlinesAndDoubledQuotes() {
        let table = csv("name,note\n\"Doe, Jane\",\"line 1\nline 2\"\n\"say \"\"hi\"\"\",x")
        XCTAssertEqual(table.header, ["name", "note"])
        XCTAssertEqual(table.rows, [["Doe, Jane", "line 1\nline 2"], ["say \"hi\"", "x"]])
    }

    func testLineEndingsBlankLinesAndMissingFinalNewline() {
        let expected = [["1", "2"], ["3", "4"]]
        XCTAssertEqual(csv("a,b\r\n1,2\r\n3,4\r\n").rows, expected)
        XCTAssertEqual(csv("a,b\r1,2\r3,4").rows, expected)
        XCTAssertEqual(csv("a,b\n1,2\n\n3,4").rows, expected)
    }

    func testUnevenRowsAndEmptyCellsAreKept() {
        let table = csv("a,b\n1\n1,2,3\n,\n\"\"\n")
        XCTAssertEqual(table.rows, [["1"], ["1", "2", "3"], ["", ""], [""]])
        XCTAssertEqual(table.columnCount, 3)
    }

    func testThaiTextAndByteOrderMark() {
        let table = csv("\u{FEFF}ชื่อ,จังหวัด\nสมชาย,\"กรุงเทพฯ, ไทย\"")
        XCTAssertEqual(table.header, ["ชื่อ", "จังหวัด"])
        XCTAssertEqual(table.rows, [["สมชาย", "กรุงเทพฯ, ไทย"]])
    }

    func testQuoteInsideAnUnquotedFieldIsLiteral() {
        XCTAssertEqual(csv("size,n\n5\" pipe,2\n6,3").rows, [["5\" pipe", "2"], ["6", "3"]])
    }

    func testEmptyInputHasNoColumns() {
        XCTAssertEqual(csv("").columnCount, 0)
        XCTAssertEqual(csv("\n\n").columnCount, 0)
    }

    // TC-1002
    func testDelimiterDetection() {
        XCTAssertEqual(csv("a;b;c\n1,5;2;3").rows, [["1,5", "2", "3"]])
        XCTAssertEqual(csv("a\tb\n1\t2").rows, [["1", "2"]])
        XCTAssertEqual(csv("\"x;y;z\",b\n1,2").header, ["x;y;z", "b"])
        XCTAssertEqual(csv("single\n1").rows, [["1"]])
        XCTAssertEqual(DelimitedTextParser.parse("a,b\tc\n1,2\t3", fileExtension: "TSV").rows, [["1,2", "3"]])
    }

    func testOnlyCSVAndTSVAreDelimited() {
        XCTAssertTrue(DelimitedTextParser.isDelimited(fileExtension: "CSV"))
        XCTAssertTrue(DelimitedTextParser.isDelimited(fileExtension: "tsv"))
        XCTAssertFalse(DelimitedTextParser.isDelimited(fileExtension: "txt"))
    }
}
