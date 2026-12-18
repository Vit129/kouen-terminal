#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

public enum UnixSocketIOError: Error {
    case writeFailed
    case pollFailed
    case timeout
    case payloadTooLarge(Int)
}

/// Shared bounded Unix stream socket read/write helpers extracted from `DaemonClient`
/// so daemon RPC and `SleepHelperClient` share identical `EINTR`/`ECONNRESET`/`poll` handling.
public enum UnixSocketIO {
    public static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let result = sysWrite(fd, base.advanced(by: written), raw.count - written)
                if result > 0 {
                    written += result
                    continue
                }
                if result < 0, errno == EINTR { continue }
                throw UnixSocketIOError.writeFailed
            }
        }
    }

    public static func waitForReadable(fd: Int32, timeout: TimeInterval) throws -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let timeoutMS = max(0, Int32((timeout * 1000).rounded(.up)))
        while true {
            let result = poll(&pfd, 1, timeoutMS)
            if result > 0 {
                return (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0
            }
            if result == 0 { return false }
            if errno == EINTR { continue }
            throw UnixSocketIOError.pollFailed
        }
    }

    public static func sendAndReceiveFrame<Request: Encodable, Response: Decodable>(
        fd: Int32,
        request: Request,
        maxPayloadLength: Int,
        timeout: TimeInterval
    ) throws -> Response {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = try encoder.encode(request)
        guard body.count <= maxPayloadLength else {
            throw UnixSocketIOError.payloadTooLarge(body.count)
        }
        var length = UInt32(body.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        try writeAll(frame, to: fd)

        var buffer = Data()
        let deadline = MonotonicClock.nowSeconds() + timeout
        var temp = [UInt8](repeating: 0, count: 65_536)
        while true {
            let remaining = deadline - MonotonicClock.nowSeconds()
            guard remaining > 0 else { break }
            guard try waitForReadable(fd: fd, timeout: remaining) else { break }
            let count = sysRead(fd, &temp, temp.count)
            if count > 0 {
                buffer.append(contentsOf: temp.prefix(count))
                if let decoded: Response = try decodeFrame(from: &buffer, maxPayloadLength: maxPayloadLength) {
                    return decoded
                }
            } else if count == 0 {
                if let decoded: Response = try decodeFrame(from: &buffer, maxPayloadLength: maxPayloadLength) {
                    return decoded
                }
                break
            } else if errno != EINTR, errno != EAGAIN {
                break
            }
        }
        throw UnixSocketIOError.timeout
    }

    private static func decodeFrame<Response: Decodable>(from buffer: inout Data, maxPayloadLength: Int) throws -> Response? {
        guard buffer.count >= 4 else { return nil }
        let b = buffer.startIndex
        let length = (UInt32(buffer[b]) << 24)
            | (UInt32(buffer[b + 1]) << 16)
            | (UInt32(buffer[b + 2]) << 8)
            | UInt32(buffer[b + 3])
        guard Int(length) <= maxPayloadLength else {
            throw UnixSocketIOError.payloadTooLarge(Int(length))
        }
        let total = 4 + Int(length)
        guard buffer.count >= total else { return nil }
        let payload = buffer.subdata(in: (b + 4)..<(b + total))
        buffer.removeFirst(total)
        return try JSONDecoder().decode(Response.self, from: payload)
    }
}
