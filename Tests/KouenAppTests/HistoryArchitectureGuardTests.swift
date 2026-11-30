import Foundation
import XCTest

/// Keeps the History UI free of hardcoded fonts, colors and strings (Dev-QA architecture guard).
final class HistoryArchitectureGuardTests: XCTestCase {
    private static let rules: [(name: String, pattern: String, fix: String, skipsStringsFile: Bool)] = [
        ("hardcoded font size", #"\.system\(size:"#, "use a KouenDesign.Typography.SUI.history(...) token", false),
        ("hardcoded color", #"Color\.purple|Color\.accentColor|Color\(red:|#[0-9A-Fa-f]{6}\b"#,
         "use a KouenDesign chrome / Colors.SUI token", false),
        ("string literal in UI text API",
         #"(Text|Button|Label|Toggle|TextField|Picker|Menu|Section|\.help|\.accessibilityLabel|\.navigationTitle)\(""#,
         "use HistoryStrings", true),
        ("grouping logic in UI", #"Dictionary\(grouping:.*projectRoot|\.sorted \{[^}]*updatedAt"#,
         "use KouenCore AgentHistoryGrouping", false),
    ]

    private func historySources() throws -> [(name: String, text: String)] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent("Apps/Kouen/Sources/KouenApp/UI/History")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty, "History sources not found at \(dir.path)")
        return try files.map { ($0.lastPathComponent, Self.strippingComments(try String(contentsOf: $0, encoding: .utf8))) }
    }

    private static func strippingComments(_ text: String) -> String {
        let block = text.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        return block.replacingOccurrences(of: #"(?m)^\s*//.*$|\s//.*$"#, with: "", options: .regularExpression)
    }

    func testTC6923_FE_AG_HistoryUIUsesTokensAndStringsSource() throws {
        var violations: [String] = []
        for source in try historySources() {
            for rule in Self.rules where !(rule.skipsStringsFile && source.name == "HistoryStrings.swift") {
                let lines = source.text.components(separatedBy: "\n")
                for (index, line) in lines.enumerated()
                where line.range(of: rule.pattern, options: .regularExpression) != nil {
                    violations.append("\(source.name):\(index + 1) \(rule.name) -> \(rule.fix): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertTrue(violations.isEmpty,
                      "History UI must use HistoryStrings / KouenDesign tokens:\n" + violations.joined(separator: "\n"))
    }
}
