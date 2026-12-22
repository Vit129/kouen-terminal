import Foundation
import XCTest
@testable import KouenApp

@MainActor
final class ModelKeyStoreTests: XCTestCase {
    // ponytail: Keychain read/write itself (saveKey/loadKey/deleteKey) has no test here —
    // SecItemAdd needs a code-signed, keychain-access-group-entitled process to behave
    // deterministically, which this test runner isn't. Covering it needs a signed test bundle
    // or a protocol-seam fake in front of Security.framework — upgrade path if this ever flakes
    // in CI. The custom-endpoint metadata below (plain JSON file, no Keychain) is fully testable.

    private var home: URL!
    private var previousHome: String?

    // A temporary home: tests started from a Kouen pane inherit the real KOUEN_HOME, and the
    // cleanup below would delete the user's own endpoints and their Keychain keys.
    override func setUpWithError() throws {
        try super.setUpWithError()
        previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        home = FileManager.default.temporaryDirectory.appendingPathComponent("model-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("KOUEN_HOME", home.path, 1)
        XCTAssertEqual(ModelKeyStore.loadCustomEndpoints().count, 0)
    }

    override func tearDown() {
        // Setup may have failed before the switch; never clean up in any other home.
        if let home, getenv("KOUEN_HOME").map({ String(cString: $0) }) == home.path {
            for endpoint in ModelKeyStore.loadCustomEndpoints() {
                ModelKeyStore.removeCustomEndpoint(id: endpoint.id)
            }
            if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
            try? FileManager.default.removeItem(at: home)
        }
        super.tearDown()
    }

    func testCustomEndpointRoundTripsThroughJSONFile() {
        let endpoint = CustomModelEndpoint(name: "kouen-test-endpoint", baseURL: "https://example.invalid/v1")
        ModelKeyStore.addCustomEndpoint(endpoint, key: "unused-in-this-assertion")

        let loaded = ModelKeyStore.loadCustomEndpoints()
        XCTAssertTrue(loaded.contains { $0.id == endpoint.id && $0.name == "kouen-test-endpoint" })
    }

    func testRemoveCustomEndpointDropsItFromMetadata() {
        let endpoint = CustomModelEndpoint(name: "kouen-test-endpoint-2", baseURL: "https://example.invalid/v2")
        ModelKeyStore.addCustomEndpoint(endpoint, key: "unused-in-this-assertion")
        XCTAssertTrue(ModelKeyStore.loadCustomEndpoints().contains { $0.id == endpoint.id })

        ModelKeyStore.removeCustomEndpoint(id: endpoint.id)
        XCTAssertFalse(ModelKeyStore.loadCustomEndpoints().contains { $0.id == endpoint.id })
    }
}
