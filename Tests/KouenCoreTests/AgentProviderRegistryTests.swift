import XCTest
@testable import KouenCore
@testable import KouenIPC

final class AgentProviderRegistryTests: XCTestCase {
    func testAllAgentKindsHaveValidDescriptorsAndUniqueSortOrder() {
        var seenSortOrders = Set<Int>()
        for kind in AgentKind.allCases {
            let desc = AgentProviderRegistry.descriptor(for: kind)
            XCTAssertEqual(desc.kind, kind)
            XCTAssertFalse(desc.displayName.isEmpty, "\(kind) displayName")
            XCTAssertFalse(desc.shortName.isEmpty, "\(kind) shortName")
            XCTAssertFalse(desc.automationLabel.isEmpty, "\(kind) automationLabel")
            XCTAssertEqual(desc.chip.count, 2, "\(kind) chip should be 2 chars")
            XCTAssertEqual(desc.dotHex.count, 6, "\(kind) dotHex should be 6 hex digits")
            XCTAssertFalse(desc.binary.isEmpty, "\(kind) binary")
            XCTAssertTrue(seenSortOrders.insert(desc.sortOrder).inserted, "duplicate sortOrder for \(kind)")
        }
        XCTAssertEqual(AgentProviderRegistry.all.count, AgentKind.allCases.count)
        XCTAssertEqual(AgentProviderRegistry.sortedForDisplay.map(\.sortOrder), Array(0..<AgentKind.allCases.count))
    }

    func testAliasesAreCollisionFreeAcrossDistinctKinds() {
        var seenAliases: [String: AgentKind] = [:]
        for desc in AgentProviderRegistry.all {
            let keys = Set(desc.aliases.map { $0.lowercased() } + [desc.binary.lowercased()])
            for key in keys {
                if let existing = seenAliases[key] {
                    XCTAssertEqual(existing, desc.kind, "alias '\(key)' collides between \(existing) and \(desc.kind)")
                } else {
                    seenAliases[key] = desc.kind
                }
            }
        }
    }

    func testResolveKindUnifiesLaunchCommandsAndHookInstaller() {
        let cases: [(String, AgentKind)] = [
            ("claude", .claudeCode),
            ("claude-code", .claudeCode),
            ("cc", .claudeCode),
            ("codex", .codex),
            ("cx", .codex),
            ("agy", .antigravity),
            ("antigravity", .antigravity),
            ("ag", .antigravity),
            ("copilot", .copilot),
            ("github-copilot", .copilot),
            ("gh-copilot", .copilot),
            ("gh", .copilot),
            ("cursor", .cursor),
            ("cursor-agent", .cursor),
            ("kiro", .kiro),
            ("kiro-cli", .kiro),
            ("openclaw", .openClaw),
            ("claw", .openClaw),
            ("grok-build", .grok),
        ]
        for (raw, expected) in cases {
            XCTAssertEqual(AgentProviderRegistry.resolveKind(from: raw), expected, "resolveKind(\(raw))")
            XCTAssertEqual(AgentLaunchCommands.kind(from: raw), expected, "AgentLaunchCommands.kind(\(raw))")
            XCTAssertEqual(AgentHookInstaller.resolveAgentName(raw), expected, "AgentHookInstaller.resolveAgentName(\(raw))")
        }
        XCTAssertNil(AgentProviderRegistry.resolveKind(from: ""))
        XCTAssertNil(AgentProviderRegistry.resolveKind(from: "nonsense-agent"))
    }

    func testParityWithAgentTableAndLaunchConfigs() {
        let tableKinds = Set(AgentTable.default.entries.map(\.kind))
        for kind in AgentKind.allCases {
            let desc = AgentProviderRegistry.descriptor(for: kind)
            XCTAssertEqual(kind.displayName, desc.displayName)
            XCTAssertEqual(kind.chip, desc.chip)
            XCTAssertEqual(kind.dotHex, desc.dotHex)
            XCTAssertEqual(AgentLaunchCommands.configs[kind]?.binary, desc.binary)
            if kind == .generic {
                XCTAssertFalse(tableKinds.contains(kind))
            } else {
                XCTAssertTrue(tableKinds.contains(kind))
            }
        }
    }

    func testParityWithMCPConfigAndHandoffPrompt() {
        XCTAssertNotNil(MCPConfigWriter.configURL(for: .claudeCode))
        XCTAssertNotNil(MCPConfigWriter.configURL(for: .codex))
        XCTAssertNotNil(MCPConfigWriter.configURL(for: .antigravity))
        XCTAssertNotNil(MCPConfigWriter.configURL(for: .kiro))
        XCTAssertNil(MCPConfigWriter.configURL(for: .copilot))

        XCTAssertTrue(AgentHandoffBuilder.handoffSkillPrompt(for: .antigravity)?.hasPrefix("/handoff ") == true)
        XCTAssertTrue(AgentHandoffBuilder.handoffSkillPrompt(for: .codex)?.hasPrefix("$handoff ") == true)
        XCTAssertNil(AgentHandoffBuilder.handoffSkillPrompt(for: .claudeCode))
    }
}
