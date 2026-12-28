import Foundation
import XCTest

/// Architecture boundary guard mirroring ARCHITECTURE.md ("Layers and Dependency Direction")
/// and Package.swift. Scans real Swift sources with plain Foundation (no swift-syntax),
/// ignores comments/string contents without breaking on `//` inside URLs/strings, and
/// enforces a shrink-only JSON baseline for pre-existing violations.
final class ArchitectureGuardTests: XCTestCase {
    private struct LayerSpec {
        let name: String
        let path: String
        let allowedKouenImports: Set<String>
        let isHeadless: Bool
    }

    private struct Violation: Equatable {
        let rule: String
        let file: String
        let line: Int
        let detail: String
        let fix: String

        var message: String { "[\(rule)] \(file):\(line) \(detail) — Fix: \(fix)" }
    }

    /// Single source of truth mirroring ARCHITECTURE.md and Package.swift.
    private static let layers: [LayerSpec] = [
        .init(name: "KouenIPC", path: "Packages/KouenIPC/Sources/KouenIPC", allowedKouenImports: [], isHeadless: true),
        .init(name: "KouenSettings", path: "Packages/KouenSettings/Sources/KouenSettings", allowedKouenImports: ["KouenIPC"], isHeadless: true),
        .init(name: "KouenCommands", path: "Packages/KouenCommands/Sources/KouenCommands", allowedKouenImports: ["KouenIPC"], isHeadless: true),
        .init(name: "KouenCore", path: "Packages/KouenCore/Sources/KouenCore", allowedKouenImports: ["KouenIPC", "KouenSettings", "KouenCommands"], isHeadless: true),
        .init(name: "KouenGit", path: "Packages/KouenGit/Sources/KouenGit", allowedKouenImports: ["KouenCore"], isHeadless: true),
        .init(name: "KouenTerminalEngine", path: "Packages/KouenTerminalEngine/Sources/KouenTerminalEngine", allowedKouenImports: [], isHeadless: true),
        .init(name: "KouenCopyMode", path: "Packages/KouenCopyMode/Sources/KouenCopyMode", allowedKouenImports: ["KouenCore", "KouenTerminalEngine"], isHeadless: true),
        .init(name: "KouenCompositor", path: "Packages/KouenCompositor/Sources/KouenCompositor", allowedKouenImports: ["KouenCore", "KouenTerminalEngine", "KouenCopyMode", "KouenCommands"], isHeadless: true),
        .init(name: "KouenTheme", path: "Packages/KouenTheme/Sources/KouenTheme", allowedKouenImports: [], isHeadless: true),
        .init(name: "KouenLSP", path: "Packages/KouenLSP/Sources/KouenLSP", allowedKouenImports: ["KouenCore", "KouenIPC", "KouenSettings", "KouenCommands"], isHeadless: true),
        .init(name: "KouenTerminalRenderer", path: "Packages/KouenTerminalRenderer/Sources/KouenTerminalRenderer", allowedKouenImports: ["KouenCore", "KouenTerminalEngine", "KouenTheme"], isHeadless: false),
        .init(name: "KouenTerminalKit", path: "Packages/KouenTerminalKit/Sources/KouenTerminalKit", allowedKouenImports: ["KouenCore", "KouenTerminalEngine", "KouenCopyMode", "KouenTerminalRenderer", "KouenTheme", "KouenCompositor"], isHeadless: false),
        .init(name: "KouenOnboarding", path: "Packages/KouenOnboarding/Sources/KouenOnboarding", allowedKouenImports: ["KouenCore", "KouenIPC", "KouenSettings", "KouenCommands", "KouenTerminalEngine", "KouenTerminalRenderer", "KouenTheme", "KouenCompositor"], isHeadless: false),
        .init(name: "KouenApp", path: "Apps/Kouen/Sources/KouenApp", allowedKouenImports: ["KouenCore", "KouenGit", "KouenIPC", "KouenSettings", "KouenCommands", "KouenTerminalEngine", "KouenTerminalKit", "KouenTheme", "KouenLSP", "KouenSyntaxResources", "KouenOnboarding"], isHeadless: false),
        .init(name: "KouenDaemonCore", path: "Packages/KouenDaemon/Sources/KouenDaemon", allowedKouenImports: ["KouenCore", "KouenTerminalEngine", "CKouenSys", "KouenSettings", "KouenTheme"], isHeadless: true),
        .init(name: "KouenDaemon", path: "Packages/KouenDaemon/Sources/KouenDaemonMain", allowedKouenImports: ["KouenDaemonCore"], isHeadless: true),
        .init(name: "KouenCLI", path: "Tools/kouen/Sources/KouenCLI", allowedKouenImports: ["KouenCore", "KouenGit", "KouenTerminalEngine", "KouenCopyMode", "KouenCompositor", "KouenTheme", "KouenLSP", "CKouenSys"], isHeadless: true),
        .init(name: "KouenMCP", path: "Tools/kouen-mcp/Sources/KouenMCP", allowedKouenImports: ["KouenCore", "KouenIPC", "KouenSettings", "KouenCommands"], isHeadless: true),
        .init(name: "KouenSleepHelperCore", path: "Packages/KouenSleepHelperCore/Sources/KouenSleepHelperCore", allowedKouenImports: ["KouenIPC"], isHeadless: false),
        .init(name: "KouenSleepHelper", path: "Tools/kouen-sleep-helper/Sources/KouenSleepHelper", allowedKouenImports: ["KouenIPC", "KouenSleepHelperCore"], isHeadless: false),
    ]

    private static let forbiddenUIFrameworks: Set<String> = ["AppKit", "SwiftUI", "UIKit", "Metal", "MetalKit"]
    private static let uiPath = "Apps/Kouen/Sources/KouenApp/UI"
    private static let designFileSuffix = "KouenDesign.swift"

    private static let importRegex = try! NSRegularExpression(
        pattern: #"(?:^|;)[ \t]*(?:(?:@testable|@preconcurrency|@retroactive)\s+)*(?:(?:public|internal|package|fileprivate|private|open)\s+)*import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?([A-Za-z_][A-Za-z0-9_]*)"#,
        options: [.anchorsMatchLines]
    )
    private static let fontLiteralRegex = try! NSRegularExpression(
        pattern: #"systemFont\s*\(\s*ofSize:\s*\d+(?:\.\d+)?|\.font\s*\(\s*\.system\s*\(\s*size:\s*\d+(?:\.\d+)?"#
    )
    private static let colorLiteralRegex = try! NSRegularExpression(
        pattern: #"\b(?:NSColor|Color)\s*\(\s*(?:(?:calibrated|device|generic|srgb|displayP3)?(?:Red|White|Hue)\s*:|(?:red|white|hue|hex)\s*:|srgbRed\s*:|displayP3Red\s*:)"#
    )

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath) // Tests/KouenCoreTests/ArchitectureGuardTests.swift
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var fixturesDir: URL {
        repoRoot.appendingPathComponent("Tests/KouenCoreTests/ArchitectureGuardFixtures")
    }

    // MARK: - Tests

    func testLayerImportsMatchArchitectureAndPackageSwift() throws {
        var violations: [Violation] = []
        for layer in Self.layers {
            let files = try swiftFiles(under: layer.path)
            XCTAssertFalse(files.isEmpty, "Layer \(layer.name) scanned 0 Swift files at \(layer.path)")
            for (relPath, content) in files {
                violations.append(contentsOf: checkLayerImports(in: content, file: relPath, layer: layer))
            }
        }
        let failures = compareAgainstBaseline(rule: "layer-imports", violations: violations, baseline: try loadBaseline())
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    func testHeadlessTargetsNeverImportUIFrameworks() throws {
        var violations: [Violation] = []
        for layer in Self.layers where layer.isHeadless {
            let files = try swiftFiles(under: layer.path)
            XCTAssertFalse(files.isEmpty, "Headless target \(layer.name) scanned 0 Swift files at \(layer.path)")
            for (relPath, content) in files {
                violations.append(contentsOf: checkHeadlessImports(in: content, file: relPath, target: layer.name))
            }
        }
        XCTAssertTrue(violations.isEmpty, violations.map(\.message).joined(separator: "\n"))
    }

    func testCLIAndMCPNeverImportDaemonCore() throws {
        var violations: [Violation] = []
        for layer in Self.layers where layer.name == "KouenCLI" || layer.name == "KouenMCP" {
            let files = try swiftFiles(under: layer.path)
            XCTAssertFalse(files.isEmpty, "Client target \(layer.name) scanned 0 Swift files at \(layer.path)")
            for (relPath, content) in files {
                violations.append(contentsOf: checkNoDaemonCoreImport(in: content, file: relPath, target: layer.name))
            }
        }
        XCTAssertTrue(violations.isEmpty, violations.map(\.message).joined(separator: "\n"))
    }

    func testUIDesignLiteralsFollowBaseline() throws {
        let files = try swiftFiles(under: Self.uiPath)
            .filter { !$0.0.hasSuffix(Self.designFileSuffix) }
        XCTAssertFalse(files.isEmpty, "UI layer scanned 0 Swift files at \(Self.uiPath)")
        var fontViolations: [Violation] = []
        var colorViolations: [Violation] = []
        for (relPath, content) in files {
            fontViolations.append(contentsOf: checkMatches(Self.fontLiteralRegex, in: content, file: relPath, rule: "ui-font-literals", detail: "literal font size", fix: "use KouenDesign.FontSize / KouenDesign.Typography in KouenDesign.swift"))
            colorViolations.append(contentsOf: checkMatches(Self.colorLiteralRegex, in: content, file: relPath, rule: "ui-color-literals", detail: "literal color value", fix: "use KouenDesign.Colors / KouenChrome.current in KouenDesign.swift"))
        }
        let baseline = try loadBaseline()
        let failures = compareAgainstBaseline(rule: "ui-font-literals", violations: fontViolations, baseline: baseline)
            + compareAgainstBaseline(rule: "ui-color-literals", violations: colorViolations, baseline: baseline)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    func testNegativeControlFixtures() throws {
        let ipc = Self.layers.first { $0.name == "KouenIPC" }!
        // Rule 1
        let r1Bad = checkLayerImports(in: try fixture("rule1_bad.fixture"), file: "rule1_bad.fixture", layer: ipc)
        XCTAssertEqual(r1Bad.map(\.line), [2, 3, 4, 5], "Expected all 4 unlisted import forms on lines 2-5")
        XCTAssertTrue(checkLayerImports(in: try fixture("rule1_good.fixture"), file: "rule1_good.fixture", layer: .init(name: "KouenSettings", path: "", allowedKouenImports: ["KouenIPC"], isHeadless: true)).isEmpty)
        // Rule 2
        let r2Bad = checkHeadlessImports(in: try fixture("rule2_bad.fixture"), file: "rule2_bad.fixture", target: "KouenCore")
        XCTAssertEqual(r2Bad.map(\.line), [2, 3, 4, 5, 6], "Expected all 5 forbidden UI imports on lines 2-6")
        XCTAssertTrue(checkHeadlessImports(in: try fixture("rule2_good.fixture"), file: "rule2_good.fixture", target: "KouenCore").isEmpty)
        // Rule 3
        let r3Bad = checkNoDaemonCoreImport(in: try fixture("rule3_bad.fixture"), file: "rule3_bad.fixture", target: "KouenCLI")
        XCTAssertEqual(r3Bad.map(\.line), [2, 3], "Expected KouenDaemonCore imports on lines 2-3")
        XCTAssertTrue(checkNoDaemonCoreImport(in: try fixture("rule3_good.fixture"), file: "rule3_good.fixture", target: "KouenCLI").isEmpty)
        // Rule 4
        let r4BadSrc = try fixture("rule4_bad.fixture")
        let r4Fonts = checkMatches(Self.fontLiteralRegex, in: r4BadSrc, file: "rule4_bad.fixture", rule: "ui-font-literals", detail: "literal font size", fix: "use KouenDesign.swift")
        let r4Colors = checkMatches(Self.colorLiteralRegex, in: r4BadSrc, file: "rule4_bad.fixture", rule: "ui-color-literals", detail: "literal color value", fix: "use KouenDesign.swift")
        XCTAssertEqual(r4Fonts.map(\.line), [4, 5])
        XCTAssertEqual(r4Colors.map(\.line), [6, 7])
        let r4GoodSrc = try fixture("rule4_good.fixture")
        XCTAssertTrue(checkMatches(Self.fontLiteralRegex, in: r4GoodSrc, file: "rule4_good.fixture", rule: "ui-font-literals", detail: "", fix: "").isEmpty)
        XCTAssertTrue(checkMatches(Self.colorLiteralRegex, in: r4GoodSrc, file: "rule4_good.fixture", rule: "ui-color-literals", detail: "", fix: "").isEmpty)
    }

    func testSlashesInStringsDoNotSwallowFollowingImport() {
        let src = """
        let url = "https://example.com // not a comment"; import AppKit
        let next = 1
        import Metal
        """
        let violations = checkHeadlessImports(in: src, file: "inline.swift", target: "KouenCore")
        XCTAssertEqual(violations.map(\.line), [1, 3])
    }

    func testBaselineRatchetDetectsRiseNewFileAndFall() {
        let baseline: [String: [String: Int]] = ["ui-font-literals": ["a.swift": 2, "b.swift": 1]]
        let v = { (file: String, line: Int) in
            Violation(rule: "ui-font-literals", file: file, line: line, detail: "d", fix: "f")
        }
        // Rise
        let rise = compareAgainstBaseline(rule: "ui-font-literals", violations: [v("a.swift", 1), v("a.swift", 2), v("a.swift", 3), v("b.swift", 1)], baseline: baseline)
        XCTAssertTrue(rise.contains { $0.contains("a.swift") && $0.contains("baseline is 2, found 3") })
        // New file
        let added = compareAgainstBaseline(rule: "ui-font-literals", violations: [v("a.swift", 1), v("a.swift", 2), v("b.swift", 1), v("new.swift", 4)], baseline: baseline)
        XCTAssertTrue(added.contains { $0.contains("new.swift:4") })
        // Fall
        let fall = compareAgainstBaseline(rule: "ui-font-literals", violations: [v("a.swift", 1)], baseline: baseline)
        XCTAssertTrue(fall.contains { $0.contains("a.swift") && $0.lowercased().contains("lower the baseline") })
        XCTAssertTrue(fall.contains { $0.contains("b.swift") && $0.lowercased().contains("lower the baseline") })
    }

    // MARK: - Rule checks

    private func checkLayerImports(in source: String, file: String, layer: LayerSpec) -> [Violation] {
        parseImports(in: source).compactMap { module, line in
            let isKouen = module.hasPrefix("Kouen") || module == "CKouenSys"
            guard isKouen, !layer.allowedKouenImports.contains(module) else { return nil }
            return Violation(
                rule: "layer-imports",
                file: file,
                line: line,
                detail: "\(layer.name) imports unlisted module '\(module)'",
                fix: "remove the import or declare '\(module)' in Package.swift and ARCHITECTURE.md"
            )
        }
    }

    private func checkHeadlessImports(in source: String, file: String, target: String) -> [Violation] {
        parseImports(in: source).compactMap { module, line in
            guard Self.forbiddenUIFrameworks.contains(module) else { return nil }
            return Violation(
                rule: "headless-no-ui",
                file: file,
                line: line,
                detail: "headless target \(target) imports UI framework '\(module)'",
                fix: "move UI code into a macOS target (KouenApp / KouenTerminalKit / KouenTerminalRenderer / KouenOnboarding)"
            )
        }
    }

    private func checkNoDaemonCoreImport(in source: String, file: String, target: String) -> [Violation] {
        parseImports(in: source).compactMap { module, line in
            guard module == "KouenDaemonCore" else { return nil }
            return Violation(
                rule: "client-no-daemon-core",
                file: file,
                line: line,
                detail: "client target \(target) imports 'KouenDaemonCore'",
                fix: "use shared IPC/Core contracts over the daemon socket instead"
            )
        }
    }

    private func checkMatches(_ regex: NSRegularExpression, in source: String, file: String, rule: String, detail: String, fix: String) -> [Violation] {
        let stripped = stripCommentsAndStrings(source)
        let ns = stripped as NSString
        return regex.matches(in: stripped, range: NSRange(location: 0, length: ns.length)).map { match in
            let line = lineNumber(atUTF16Offset: match.range.location, in: stripped)
            return Violation(rule: rule, file: file, line: line, detail: "\(detail) '\(ns.substring(with: match.range))'", fix: fix)
        }
    }

    // MARK: - Baseline

    private func loadBaseline() throws -> [String: [String: Int]] {
        let data = try Data(contentsOf: fixturesDir.appendingPathComponent("baseline.json"))
        return try JSONDecoder().decode([String: [String: Int]].self, from: data)
    }

    private func compareAgainstBaseline(rule: String, violations: [Violation], baseline: [String: [String: Int]]) -> [String] {
        let expected = baseline[rule] ?? [:]
        let grouped = Dictionary(grouping: violations, by: \.file)
        var failures: [String] = []
        for file in Set(expected.keys).union(grouped.keys).sorted() {
            let found = grouped[file] ?? []
            let actual = found.count
            guard let base = expected[file] else {
                failures.append(contentsOf: found.map(\.message))
                continue
            }
            if actual > base {
                failures.append("[\(rule)] \(file) regression: baseline is \(base), found \(actual) — Fix: remove new violation(s)")
                failures.append(contentsOf: found.map(\.message))
            } else if actual < base {
                failures.append("[\(rule)] \(file) improved: baseline is \(base), found \(actual) — Fix: lower the baseline in baseline.json")
            }
        }
        return failures
    }

    // MARK: - Scanning & Lexing

    private func fixture(_ name: String) throws -> String {
        try String(contentsOf: fixturesDir.appendingPathComponent(name), encoding: .utf8)
    }

    private func swiftFiles(under relativeDir: String) throws -> [(String, String)] {
        let dirURL = repoRoot.appendingPathComponent(relativeDir)
        guard let enumerator = FileManager.default.enumerator(at: dirURL, includingPropertiesForKeys: nil) else {
            return []
        }
        var results: [(String, String)] = []
        let rootPrefix = repoRoot.path.hasSuffix("/") ? repoRoot.path : repoRoot.path + "/"
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let rel = url.path.hasPrefix(rootPrefix) ? String(url.path.dropFirst(rootPrefix.count)) : url.path
            results.append((rel, try String(contentsOf: url, encoding: .utf8)))
        }
        return results.sorted { $0.0 < $1.0 }
    }

    private func parseImports(in source: String) -> [(module: String, line: Int)] {
        let stripped = stripCommentsAndStrings(source)
        let ns = stripped as NSString
        return Self.importRegex.matches(in: stripped, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            guard match.numberOfRanges > 1 else { return nil }
            let module = ns.substring(with: match.range(at: 1))
            let line = lineNumber(atUTF16Offset: match.range(at: 1).location, in: stripped)
            return (module, line)
        }
    }

    private func lineNumber(atUTF16Offset offset: Int, in text: String) -> Int {
        var line = 1
        var count = 0
        for codeUnit in text.utf16 {
            if count >= offset { break }
            if codeUnit == 0x0A { line += 1 }
            count += 1
        }
        return line
    }

    /// Blanks comments (line + nested block) and string literal contents while keeping all
    /// newlines verbatim so line numbers never drift and `//` inside URLs/strings is harmless.
    private func stripCommentsAndStrings(_ src: String) -> String {
        let chars = Array(src.unicodeScalars)
        var out: [UnicodeScalar] = []
        out.reserveCapacity(chars.count)
        let space = UnicodeScalar(0x20)!
        let newline = UnicodeScalar(0x0A)!
        let quote = UnicodeScalar(0x22)!
        let slash = UnicodeScalar(0x2F)!
        let star = UnicodeScalar(0x2A)!
        let backslash = UnicodeScalar(0x5C)!

        var i = 0
        let n = chars.count
        var blockDepth = 0
        var inLineComment = false
        var inString = false
        var inMultiline = false

        while i < n {
            let ch = chars[i]
            let next: UnicodeScalar? = (i + 1 < n) ? chars[i + 1] : nil
            let isTriple = ch == quote && next == quote && (i + 2 < n && chars[i + 2] == quote)

            if inLineComment {
                if ch == newline { inLineComment = false; out.append(newline) } else { out.append(space) }
                i += 1
            } else if blockDepth > 0 {
                if ch == slash && next == star { blockDepth += 1; out.append(space); out.append(space); i += 2 }
                else if ch == star && next == slash { blockDepth -= 1; out.append(space); out.append(space); i += 2 }
                else if ch == newline { out.append(newline); i += 1 }
                else { out.append(space); i += 1 }
            } else if inMultiline {
                if isTriple { inMultiline = false; out.append(quote); out.append(quote); out.append(quote); i += 3 }
                else if ch == backslash, let nx = next { out.append(space); out.append(nx == newline ? newline : space); i += 2 }
                else if ch == newline { out.append(newline); i += 1 }
                else { out.append(space); i += 1 }
            } else if inString {
                if ch == backslash, let nx = next { out.append(space); out.append(nx == newline ? newline : space); i += 2 }
                else if ch == quote { inString = false; out.append(quote); i += 1 }
                else if ch == newline { inString = false; out.append(newline); i += 1 }
                else { out.append(space); i += 1 }
            } else {
                if ch == slash && next == slash { inLineComment = true; out.append(space); out.append(space); i += 2 }
                else if ch == slash && next == star { blockDepth = 1; out.append(space); out.append(space); i += 2 }
                else if isTriple { inMultiline = true; out.append(quote); out.append(quote); out.append(quote); i += 3 }
                else if ch == quote { inString = true; out.append(quote); i += 1 }
                else { out.append(ch); i += 1 }
            }
        }
        return String(String.UnicodeScalarView(out))
    }
}
