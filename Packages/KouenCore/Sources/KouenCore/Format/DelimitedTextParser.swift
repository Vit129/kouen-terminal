import Foundation

/// CSV/TSV content split into cells. The first record is the header.
public struct DelimitedTable: Equatable, Sendable {
    public let header: [String]
    public let rows: [[String]]
    public let columnCount: Int

    public init(records: [[String]]) {
        header = records.first ?? []
        rows = Array(records.dropFirst())
        columnCount = records.reduce(0) { max($0, $1.count) }
    }
}

/// RFC 4180 style parser. Works on UTF-8 bytes: the delimiter, quote and line breaks are all
/// ASCII, so multi-byte text (Thai, Japanese) can never be split by accident.
public enum DelimitedTextParser {
    public static func isDelimited(fileExtension ext: String) -> Bool {
        ["csv", "tsv"].contains(ext.lowercased())
    }

    public static func parse(_ text: String, fileExtension ext: String) -> DelimitedTable {
        parse(text, delimiter: delimiter(for: text, fileExtension: ext))
    }

    /// `.tsv` is always tab. `.csv` takes whichever of comma, semicolon (Excel in many locales)
    /// or tab appears most outside quotes in the first record; comma wins a tie.
    static func delimiter(for text: String, fileExtension ext: String) -> UInt8 {
        if ext.lowercased() == "tsv" { return UInt8(ascii: "\t") }
        var counts: [UInt8: Int] = [:]
        var inQuotes = false
        for byte in text.utf8 {
            if byte == quote { inQuotes.toggle(); continue }
            if inQuotes { continue }
            if byte == lineFeed || byte == carriageReturn {
                if counts.isEmpty { continue }
                break
            }
            if candidates.contains(byte) { counts[byte, default: 0] += 1 }
        }
        return candidates.reduce(candidates[0]) { (counts[$1] ?? 0) > (counts[$0] ?? 0) ? $1 : $0 }
    }

    static func parse(_ text: String, delimiter: UInt8) -> DelimitedTable {
        var bytes = Array(text.utf8)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }

        var records: [[String]] = []
        var record: [String] = []
        var field: [UInt8] = []
        var inQuotes = false
        var fieldWasQuoted = false

        func endField() {
            record.append(String(decoding: field, as: UTF8.self))
            field.removeAll(keepingCapacity: true)
            fieldWasQuoted = false
        }
        func endRecord() {
            // A blank line holds no cells; keep a quoted empty value.
            if record.isEmpty && field.isEmpty && !fieldWasQuoted { return }
            endField()
            records.append(record)
            record = []
        }

        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if inQuotes {
                if byte != quote {
                    field.append(byte)
                } else if index < bytes.count, bytes[index] == quote {
                    field.append(quote)
                    index += 1
                } else {
                    inQuotes = false
                }
            } else if byte == quote, field.isEmpty, !fieldWasQuoted {
                inQuotes = true
                fieldWasQuoted = true
            } else if byte == delimiter {
                endField()
            } else if byte == lineFeed {
                endRecord()
            } else if byte == carriageReturn {
                if index < bytes.count, bytes[index] == lineFeed { index += 1 }
                endRecord()
            } else {
                field.append(byte)
            }
        }
        endRecord()
        return DelimitedTable(records: records)
    }

    private static let quote = UInt8(ascii: "\"")
    private static let lineFeed = UInt8(ascii: "\n")
    private static let carriageReturn = UInt8(ascii: "\r")
    private static let candidates = [UInt8(ascii: ","), UInt8(ascii: ";"), UInt8(ascii: "\t")]
}
