import XCTest
@testable import KouenSleepHelperCore

final class SleepHelperSecurityTests: XCTestCase {
    func test_TS_2520_BE_IT_rejectForeignUIDPeer() {
        let foreign = SleepHelperPeerCredentials(
            uid: 502,
            pid: 1234,
            executablePath: "/Applications/Kouen.app/Contents/MacOS/Kouen",
            signatureValid: true
        )
        XCTAssertFalse(SleepLeasePeerValidator.validate(credentials: foreign, consoleUserUID: 501, requireSignature: true))

        let consoleOwner = SleepHelperPeerCredentials(
            uid: 501,
            pid: 1234,
            executablePath: "/Applications/Kouen.app/Contents/MacOS/Kouen",
            signatureValid: true
        )
        XCTAssertTrue(SleepLeasePeerValidator.validate(credentials: consoleOwner, consoleUserUID: 501, requireSignature: true))

        let rootOwner = SleepHelperPeerCredentials(
            uid: 0,
            pid: 1234,
            executablePath: "/Applications/Kouen.app/Contents/MacOS/KouenDaemon",
            signatureValid: true
        )
        XCTAssertTrue(SleepLeasePeerValidator.validate(credentials: rootOwner, consoleUserUID: 501, requireSignature: true))
    }

    func test_TS_2521_BE_IT_rejectUnauthorizedExecutableOrInvalidSignature() {
        let badBinary = SleepHelperPeerCredentials(
            uid: 501,
            pid: 1234,
            executablePath: "/usr/bin/python3",
            signatureValid: true
        )
        XCTAssertFalse(SleepLeasePeerValidator.validate(credentials: badBinary, consoleUserUID: 501, requireSignature: false))

        let badSig = SleepHelperPeerCredentials(
            uid: 501,
            pid: 1234,
            executablePath: "/tmp/fake/Kouen",
            signatureValid: false
        )
        XCTAssertFalse(SleepLeasePeerValidator.validate(credentials: badSig, consoleUserUID: 501, requireSignature: true))
        XCTAssertTrue(SleepLeasePeerValidator.validate(credentials: badSig, consoleUserUID: 501, requireSignature: false))
    }
}
