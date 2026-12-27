import XCTest
@testable import KouenCore

final class PartialFileReaderTests: XCTestCase {
    private var url: URL!

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: url) }

    private func read(_ text: String, _ edge: PartialFileText.Edge, _ bytes: Int) throws -> PartialFileText? {
        try Data(text.utf8).write(to: url)
        return try PartialFileReader.read(url, edge: edge, maxBytes: bytes)
    }

    // TC-1011
    func testPartsHoldWholeLines() throws {
        let text = (1...9).map { "line \($0)" }.joined(separator: "\n") + "\n"
        XCTAssertEqual(try read(text, .end, 25)?.text, "line 7\nline 8\nline 9\n")
        XCTAssertEqual(try read(text, .beginning, 25)?.text, "line 1\nline 2\nline 3\n")
        let part = try XCTUnwrap(read(text, .end, 25))
        XCTAssertFalse(part.isComplete)
        XCTAssertEqual(part.loadedBytes, 21)
        XCTAssertEqual(part.fileSize, 63)
    }

    func testOneLongLineStillShowsAndKeepsThaiCharactersWhole() throws {
        let text = String(repeating: "ก", count: 100) + "\n"
        for size in 20...26 {
            for edge in [PartialFileText.Edge.beginning, .end] {
                let part = try XCTUnwrap(read(text, edge, size), "window \(size) \(edge)")
                XCTAssertTrue(part.text.trimmingCharacters(in: .newlines).allSatisfy { $0 == "ก" })
                XCTAssertGreaterThan(part.text.count, 5)
            }
        }
    }

    func testWholeFileInsideTheWindowIsComplete() throws {
        let part = try XCTUnwrap(read("a\nb", .end, 100))
        XCTAssertEqual(part.text, "a\nb")
        XCTAssertTrue(part.isComplete)
    }

    func testBinaryIsRejected() throws {
        try Data([0x61, 0x00, 0x62]).write(to: url)
        XCTAssertNil(try PartialFileReader.read(url, edge: .end, maxBytes: 10))
        try Data([0xFF, 0xFE, 0x41]).write(to: url)
        XCTAssertNil(try PartialFileReader.read(url, edge: .beginning, maxBytes: 10))
    }

    func testMissingFileThrows() {
        XCTAssertThrowsError(try PartialFileReader.read(url, edge: .end, maxBytes: 10))
    }

    func testLogsReadFromTheEnd() {
        XCTAssertEqual(PartialFileReader.edge(forExtension: "JSONL"), .end)
        XCTAssertEqual(PartialFileReader.edge(forExtension: "log"), .end)
        XCTAssertEqual(PartialFileReader.edge(forExtension: "csv"), .beginning)
        XCTAssertEqual(PartialFileReader.nextWindow(after: 1_000_000), 2_000_000)
        XCTAssertEqual(PartialFileReader.nextWindow(after: 12_000_000), PartialFileReader.maxWindow)
    }
}
