import Foundation
import XCTest
@testable import KouenCore
import KouenIPC

private final class SafetyFixtureState: @unchecked Sendable {
    private let lock = NSLock()
    var now: TimeInterval = 1_000
    var thermal: SystemThermalLevel = .nominal
    var power = PowerSourceSnapshot(hasBattery: true, isOnAC: false, batteryPercent: 50)

    func withLock<T>(_ body: (SafetyFixtureState) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }
}

final class SystemSafetyMonitorTests: XCTestCase {
    func test_TS_2507_BE_BL_thermalSeriousPausesAndRequires60sContinuousCooldown() {
        let state = SafetyFixtureState()
        let monitor = SystemSafetyMonitor(
            clock: { state.withLock { $0.now } },
            thermalProvider: { state.withLock { $0.thermal } },
            powerProvider: { state.withLock { $0.power } },
            thermalCooldownSeconds: 60
        )
        let settings = AwakeSettings()

        XCTAssertTrue(monitor.evaluate(settings: settings).allowsClosedLid)

        // Immediate pause on .serious
        state.withLock { $0.thermal = .serious }
        let seriousEval = monitor.evaluate(settings: settings)
        XCTAssertFalse(seriousEval.allowsClosedLid)
        XCTAssertEqual(seriousEval.pauseReasons, [.thermalSerious])

        // Recovery begins at t = 1_000
        state.withLock { $0.thermal = .nominal }
        let recoveryStart = monitor.evaluate(settings: settings)
        XCTAssertFalse(recoveryStart.allowsClosedLid)
        XCTAssertEqual(recoveryStart.thermalCooldownRemainingSeconds, 60)

        // Still paused at t = 1_059
        state.withLock { $0.now = 1_059 }
        let almostDone = monitor.evaluate(settings: settings)
        XCTAssertFalse(almostDone.allowsClosedLid)
        XCTAssertEqual(almostDone.thermalCooldownRemainingSeconds, 1)

        // Thermal spike at t = 1_059 cancels & resets cooldown
        state.withLock { $0.thermal = .serious }
        XCTAssertFalse(monitor.evaluate(settings: settings).allowsClosedLid)
        state.withLock { $0.thermal = .fair }
        let restarted = monitor.evaluate(settings: settings)
        XCTAssertFalse(restarted.allowsClosedLid)
        XCTAssertEqual(restarted.thermalCooldownRemainingSeconds, 60)

        // 59s later still paused; at 60.0s continuous < .serious -> resumes
        state.withLock { $0.now = 1_118 }
        XCTAssertFalse(monitor.evaluate(settings: settings).allowsClosedLid)
        state.withLock { $0.now = 1_119 }
        let resumed = monitor.evaluate(settings: settings)
        XCTAssertTrue(resumed.allowsClosedLid)
        XCTAssertTrue(resumed.pauseReasons.isEmpty)
        XCTAssertNil(resumed.thermalCooldownRemainingSeconds)
    }

    func testTimeAsleepCountsAsThermalCooldown() {
        let state = SafetyFixtureState()
        let monitor = SystemSafetyMonitor(
            clock: { state.withLock { $0.now } },
            thermalProvider: { state.withLock { $0.thermal } },
            powerProvider: { state.withLock { $0.power } },
            thermalCooldownSeconds: 60
        )
        let settings = AwakeSettings()
        state.withLock { $0.thermal = .serious }
        XCTAssertFalse(monitor.evaluate(settings: settings).allowsClosedLid)

        // Still hot after a long sleep: stays paused.
        state.withLock { $0.now += 900 }
        XCTAssertFalse(monitor.evaluate(settings: settings).allowsClosedLid)

        // A short sleep is not enough to skip the cooldown.
        state.withLock { $0.now += 27; $0.thermal = .nominal }
        XCTAssertFalse(monitor.evaluate(settings: settings).allowsClosedLid)
        state.withLock { $0.thermal = .serious }
        XCTAssertFalse(monitor.evaluate(settings: settings).allowsClosedLid)

        // Cool after sleeping through the whole cooldown: resumes on the first check.
        state.withLock { $0.now += 60; $0.thermal = .nominal }
        XCTAssertTrue(monitor.evaluate(settings: settings).allowsClosedLid)
    }

    func test_TS_2508_BE_BL_batteryHysteresisACOverrideAndDesktopNoBattery() {
        let state = SafetyFixtureState()
        let monitor = SystemSafetyMonitor(
            clock: { state.withLock { $0.now } },
            thermalProvider: { state.withLock { $0.thermal } },
            powerProvider: { state.withLock { $0.power } }
        )
        var settings = AwakeSettings()

        // 21% allowed -> 20% pauses -> 21%, 22% stay paused (hysteresis +3%) -> 23% resumes
        state.withLock { $0.power = PowerSourceSnapshot(hasBattery: true, isOnAC: false, batteryPercent: 21) }
        XCTAssertTrue(monitor.evaluate(settings: settings).allowsClosedLid)

        state.withLock { $0.power = PowerSourceSnapshot(hasBattery: true, isOnAC: false, batteryPercent: 20) }
        let paused20 = monitor.evaluate(settings: settings)
        XCTAssertFalse(paused20.allowsClosedLid)
        XCTAssertEqual(paused20.pauseReasons, [.batteryLow])

        state.withLock { $0.power = PowerSourceSnapshot(hasBattery: true, isOnAC: false, batteryPercent: 21) }
        XCTAssertFalse(monitor.evaluate(settings: settings).allowsClosedLid)

        state.withLock { $0.power = PowerSourceSnapshot(hasBattery: true, isOnAC: false, batteryPercent: 22) }
        XCTAssertFalse(monitor.evaluate(settings: settings).allowsClosedLid)

        state.withLock { $0.power = PowerSourceSnapshot(hasBattery: true, isOnAC: false, batteryPercent: 23) }
        XCTAssertTrue(monitor.evaluate(settings: settings).allowsClosedLid)

        // Plugging AC at 15% immediately resumes & resets latch
        state.withLock { $0.power = PowerSourceSnapshot(hasBattery: true, isOnAC: false, batteryPercent: 15) }
        XCTAssertFalse(monitor.evaluate(settings: settings).allowsClosedLid)
        state.withLock { $0.power = PowerSourceSnapshot(hasBattery: true, isOnAC: true, batteryPercent: 15) }
        XCTAssertTrue(monitor.evaluate(settings: settings).allowsClosedLid)

        // Unplugging at 21% after AC reset stays allowed (> 20%)
        state.withLock { $0.power = PowerSourceSnapshot(hasBattery: true, isOnAC: false, batteryPercent: 21) }
        XCTAssertTrue(monitor.evaluate(settings: settings).allowsClosedLid)

        // AC-only mode blocks unplugged even at 100%
        settings.requireACForClosedLid = true
        state.withLock { $0.power = PowerSourceSnapshot(hasBattery: true, isOnAC: false, batteryPercent: 100) }
        let acOnly = monitor.evaluate(settings: settings)
        XCTAssertFalse(acOnly.allowsClosedLid)
        XCTAssertEqual(acOnly.pauseReasons, [.batteryOnUnpluggedACOnly])

        // Desktop Mac (no internal battery) is never blocked even with requireACForClosedLid == true
        state.withLock { $0.power = .desktopAC }
        XCTAssertTrue(monitor.evaluate(settings: settings).allowsClosedLid)
    }
}
