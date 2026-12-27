import Foundation

/// Part of a file that is too large to open whole.
public struct PartialFileText: Equatable, Sendable {
    public enum Edge: Sendable { case beginning, end }

    public let text: String
    public let edge: Edge
    public let loadedBytes: Int
    public let fileSize: Int

    public var isComplete: Bool { loadedBytes >= fileSize }
}

public enum PartialFileReader {
    public static let initialWindow = 1_000_000
    /// NSTextView keeps every loaded character in memory with its attributes, so stop here.
    public static let maxWindow = 16_000_000

    /// Logs grow at the end, so the newest lines matter; anything else reads from the top
    /// (a CSV needs its header row).
    public static func edge(forExtension ext: String) -> PartialFileText.Edge {
        ["jsonl", "ndjson", "log", "out", "err"].contains(ext.lowercased()) ? .end : .beginning
    }

    public static func nextWindow(after window: Int) -> Int { min(window * 2, maxWindow) }

    /// Reads at most `maxBytes` from one end, cut on a whole line. Returns nil for binary content.
    public static func read(_ url: URL, edge: PartialFileText.Edge, maxBytes: Int) throws -> PartialFileText? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        let isCut = size > maxBytes
        try handle.seek(toOffset: UInt64(isCut && edge == .end ? size - maxBytes : 0))
        var data = try handle.read(upToCount: min(size, maxBytes)) ?? Data()
        if isCut { data = trimmed(data, edge: edge) }
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return nil }
        return PartialFileText(text: text, edge: edge, loadedBytes: isCut ? data.count : size, fileSize: size)
    }

    /// Drops the line that the window cut in half. When that would drop most of the window (one
    /// very long line), only the broken UTF-8 character at the cut goes.
    private static func trimmed(_ data: Data, edge: PartialFileText.Edge) -> Data {
        let lineFeed = UInt8(ascii: "\n")
        switch edge {
        case .end:
            if let cut = data.firstIndex(of: lineFeed), cut - data.startIndex < data.count / 2 {
                return Data(data[(cut + 1)...])
            }
            return Data(data.drop { $0 & 0xC0 == 0x80 })
        case .beginning:
            if let cut = data.lastIndex(of: lineFeed), cut - data.startIndex >= data.count / 2 {
                return Data(data[...cut])
            }
            var result = data
            while let last = result.last, last & 0xC0 == 0x80 { result.removeLast() }
            if let last = result.last, last >= 0xC0 { result.removeLast() }
            return Data(result)
        }
    }
}
