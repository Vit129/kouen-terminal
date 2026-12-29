#if canImport(Darwin)
import Darwin
#endif
import XCTest
@testable import KouenCore

final class EndpointTests: XCTestCase {
    func testCodableRoundTripUnix() throws {
        let endpoint = Endpoint.unix(path: "/tmp/kouen.sock")
        let data = try JSONEncoder().encode(endpoint)
        XCTAssertEqual(try JSONDecoder().decode(Endpoint.self, from: data), endpoint)
    }

    func testCodableRoundTripTCP() throws {
        let endpoint = Endpoint.tcp(host: "example.com", port: 4040)
        let data = try JSONEncoder().encode(endpoint)
        XCTAssertEqual(try JSONDecoder().decode(Endpoint.self, from: data), endpoint)
    }

    func testLocalControlSocketIsUnix() {
        guard case .unix = Endpoint.localControlSocket else {
            return XCTFail("local control socket should be a Unix endpoint")
        }
    }

    func testTCPConnectIsNotYetSupported() {
        XCTAssertThrowsError(try EndpointConnector.connect(.tcp(host: "127.0.0.1", port: 1))) { error in
            guard case EndpointError.notYetSupported = error else {
                return XCTFail("expected .notYetSupported, got \(error)")
            }
        }
    }

    func testUnixConnectRejectsOverlongPath() {
        let tooLong = "/" + String(repeating: "a", count: KouenPaths.maxSocketPathLength + 10)
        XCTAssertThrowsError(try EndpointConnector.connect(.unix(path: tooLong))) { error in
            guard case EndpointError.pathTooLong = error else {
                return XCTFail("expected .pathTooLong, got \(error)")
            }
        }
    }

    /// On a busy machine the accept thread falls behind and a full listen backlog refuses the
    /// connect; that is not what the test below checks, so wait briefly and try again.
    private func connectRetryingFullBacklog(_ path: String) throws -> Int32 {
        for _ in 0 ..< 1000 {
            if let fd = try? EndpointConnector.connect(.unix(path: path)) { return fd }
            usleep(1000)
        }
        return try EndpointConnector.connect(.unix(path: path))
    }

    #if canImport(Darwin)
    /// A peer that hangs up right after `accept` (the sleep helper does this to a caller whose
    /// signature it rejects) must not leave the client without `SO_NOSIGPIPE`: Darwin refuses
    /// `setsockopt` with EINVAL once the peer is gone, and the next write then kills the app.
    func testConnectSetsNoSigPipeEvenWhenPeerHangsUpImmediately() throws {
        let path = "/tmp/kep-\(UUID().uuidString.prefix(8)).sock"
        let listener = makeUnixStreamSocket()
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { unlink(path) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 128), 0)

        // The peer rarely hangs up inside the window, so it takes many attempts to see a regression.
        let attempts = 60_000
        let hangUp = Thread {
            for _ in 0 ..< attempts {
                let peer = accept(listener, nil, nil)
                if peer < 0 { return }
                close(peer)
            }
        }
        hangUp.start()
        defer { close(listener) }

        var unprotected = 0
        for _ in 0 ..< attempts {
            let fd = try connectRetryingFullBacklog(path)
            var value: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            let status = getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, &size)
            if status != 0 || value == 0 { unprotected += 1 }
            close(fd)
        }
        XCTAssertEqual(unprotected, 0, "\(unprotected)/\(attempts) sockets would raise SIGPIPE on write")
    }
    #endif
}
