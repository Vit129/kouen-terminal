import Foundation
import KouenCore
import XCTest
@testable import KouenApp

final class AgentQuotaPollerTests: XCTestCase {
    func testDecodesQuotaSnapshotJSONWithFractionalAndWholeSecondDates() throws {
        let json = """
        {
          "generatedAt": "2026-12-03T11:01:17.067Z",
          "providers": [
            {
              "id": "claude",
              "name": "Claude Code",
              "enabled": true,
              "windows": [
                {
                  "label": "5h",
                  "usedPercent": 12,
                  "remainingPercent": 88,
                  "resetsAt": "2026-12-03T15:00:00Z"
                },
                {
                  "label": "7d",
                  "usedPercent": 71,
                  "remainingPercent": 29,
                  "resetsAt": "2026-12-06T23:00:00.000Z"
                }
              ],
              "status": "critical",
              "updatedAt": "2026-12-03T11:00:17.000Z"
            },
            {
              "id": "agy",
              "name": "Antigravity · Gemini",
              "enabled": false,
              "windows": [
                {
                  "label": "5h",
                  "usedPercent": null,
                  "remainingPercent": null,
                  "resetsAt": null
                }
              ],
              "status": "unknown",
              "updatedAt": null
            }
          ],
          "routing": {
            "claudeToAgy": {
              "requested": "agy",
              "target": "agy",
              "reason": "agy quota is not critical.",
              "routeStatus": "Allowed"
            },
            "agyToClaude": {
              "requested": "claude",
              "target": "claude",
              "reason": "claude quota is not critical.",
              "routeStatus": "Allowed"
            }
          }
        }
        """

        let snapshot = try AgentQuotaSnapshot.decode(from: Data(json.utf8))
        XCTAssertEqual(snapshot.providers.count, 2)
        XCTAssertEqual(snapshot.providers[0].id, "claude")
        XCTAssertEqual(snapshot.providers[0].status, .critical)
        XCTAssertTrue(snapshot.providers[0].enabled)
        XCTAssertEqual(snapshot.providers[0].windows.count, 2)
        XCTAssertEqual(snapshot.providers[0].windows[0].remainingPercent, 88)
        XCTAssertEqual(snapshot.providers[0].windows[1].remainingPercent, 29)
        XCTAssertNotNil(snapshot.providers[0].updatedAt)
        XCTAssertEqual(snapshot.providers[1].status, .unknown)
        XCTAssertFalse(snapshot.providers[1].enabled)
        XCTAssertEqual(snapshot.routing?.claudeToAgy?.routeStatus, "Allowed")
    }

    func testTightestWindowShortNameStatusAndTooltip() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let updatedAt = now.addingTimeInterval(-180) // 3 min ago
        let reset5h = now.addingTimeInterval(3600)
        let reset7d = now.addingTimeInterval(86400)

        let claude = AgentQuotaSnapshot.Provider(
            id: "claude",
            name: "Claude Code",
            enabled: true,
            windows: [
                .init(label: "5h", usedPercent: 12, remainingPercent: 88, resetsAt: reset5h),
                .init(label: "7d", usedPercent: 71, remainingPercent: 29.6, resetsAt: reset7d)
            ],
            status: .critical,
            updatedAt: updatedAt
        )
        XCTAssertEqual(claude.shortName, "Claude")
        XCTAssertEqual(claude.tightestWindow?.label, "7d")
        XCTAssertEqual(claude.pillText, "Claude 29%")
        XCTAssertEqual(claude.status, .critical)

        let tooltip = claude.tooltipText(now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertTrue(tooltip.contains("Claude Code"))
        XCTAssertTrue(tooltip.contains("5h: 88% left · resets"))
        XCTAssertTrue(tooltip.contains("7d: 29% left · resets"))
        XCTAssertTrue(tooltip.contains("updated 3 min ago"))

        let agy = AgentQuotaSnapshot.Provider(
            id: "agy",
            name: "Antigravity · Gemini",
            enabled: true,
            windows: [
                .init(label: "5h", usedPercent: 60, remainingPercent: 40, resetsAt: nil),
                .init(label: "7d", usedPercent: 20, remainingPercent: 80, resetsAt: nil)
            ],
            status: .low,
            updatedAt: nil
        )
        XCTAssertEqual(agy.shortName, "Agy")
        XCTAssertEqual(agy.tightestWindow?.label, "5h")
        XCTAssertEqual(agy.pillText, "Agy 40%")
        XCTAssertTrue(agy.tooltipText(now: now).contains("updated unknown"))

        let unknownProvider = AgentQuotaSnapshot.Provider(
            id: "copilot",
            name: "GitHub Copilot",
            enabled: true,
            windows: [.init(label: "monthly", usedPercent: nil, remainingPercent: nil, resetsAt: nil)],
            status: .stale,
            updatedAt: nil
        )
        XCTAssertNil(unknownProvider.tightestWindow)
        XCTAssertEqual(unknownProvider.pillText, "Copilot —")
    }

    @MainActor
    func testMissingCLIProducesEmptyStateAndLogsOnlyOnce() async {
        var logs: [String] = []
        let poller = AgentQuotaPoller(
            settingsPathProvider: { nil },
            cliResolver: { _ in nil },
            runner: { _, _ in
                XCTFail("Runner must not be invoked when CLI is missing")
                return ProcessResult(exitCode: 0, stdout: "")
            },
            logMessage: { logs.append($0) }
        )

        await poller.refresh()
        await poller.refresh()
        await poller.refresh()

        XCTAssertNil(poller.snapshot)
        XCTAssertTrue(poller.enabledProviders.isEmpty)
        XCTAssertEqual(logs.count, 1)
    }

    @MainActor
    func testPollerPublishesEnabledProvidersFromCLIJSON() async {
        let json = """
        {
          "generatedAt": "2026-12-03T11:01:17.067Z",
          "providers": [
            {
              "id": "claude",
              "name": "Claude Code",
              "enabled": true,
              "windows": [
                {"label": "5h", "usedPercent": 10, "remainingPercent": 90, "resetsAt": null},
                {"label": "7d", "usedPercent": 20, "remainingPercent": 80, "resetsAt": null}
              ],
              "status": "ok",
              "updatedAt": "2026-12-03T11:01:00.000Z"
            },
            {
              "id": "agy",
              "name": "Antigravity · Gemini",
              "enabled": false,
              "windows": [
                {"label": "5h", "usedPercent": 5, "remainingPercent": 95, "resetsAt": null}
              ],
              "status": "ok",
              "updatedAt": "2026-12-03T11:01:00.000Z"
            }
          ]
        }
        """

        let poller = AgentQuotaPoller(
            settingsPathProvider: { "/fake/agent-bridge" },
            cliResolver: { $0 },
            runner: { executable, arguments in
                XCTAssertEqual(executable, "/fake/agent-bridge")
                XCTAssertEqual(arguments, ["quota", "--json"])
                return ProcessResult(exitCode: 0, stdout: json)
            },
            logMessage: { XCTFail("Unexpected log: \($0)") }
        )

        await poller.refresh()

        XCTAssertEqual(poller.snapshot?.providers.count, 2)
        XCTAssertEqual(poller.enabledProviders.map(\.id), ["claude"])
        XCTAssertEqual(poller.enabledProviders.first?.pillText, "Claude 80%")
    }
}
