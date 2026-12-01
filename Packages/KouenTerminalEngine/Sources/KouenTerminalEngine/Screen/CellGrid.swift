import Foundation

/// Row-major viewport cell storage with spare rows after the visible window, so a whole-viewport
/// scroll advances `origin` instead of memmoving every row (`slide`); the data only moves back
/// once the spare rows run out, making a full-screen scroll O(1) amortized per line.
/// Indexing is window-relative, so callers see a plain `count`-long array.
struct CellGrid {
    private var store: [TerminalGridCell]
    private var origin = 0
    /// Visible window length (`cols * rows`).
    let count: Int

    /// `cells.count` must be a multiple of `rowStride` (the column count).
    init(_ cells: [TerminalGridCell], rowStride: Int) {
        count = cells.count
        store = cells
        // 128 spare rows: one slide-back memmove per 128 scrolls.
        store.append(contentsOf: repeatElement(.blank, count: Swift.max(1, rowStride) * 128))
    }

    var array: [TerminalGridCell] { Array(store[origin ..< origin + count]) }

    subscript(i: Int) -> TerminalGridCell {
        get { store[origin + i] }
        set { store[origin + i] = newValue }
    }

    subscript(r: Range<Int>) -> ArraySlice<TerminalGridCell> {
        store[(origin + r.lowerBound) ..< (origin + r.upperBound)]
    }

    mutating func withUnsafeMutableBufferPointer<R>(
        _ body: (inout UnsafeMutableBufferPointer<TerminalGridCell>) throws -> R
    ) rethrows -> R {
        let o = origin, n = count
        return try store.withUnsafeMutableBufferPointer { whole in
            var window = UnsafeMutableBufferPointer(rebasing: whole[o ..< o + n])
            return try body(&window)
        }
    }

    /// Drop the top `shift` cells (whole rows) of the window and expose `shift` new cells at the bottom,
    /// which the caller must blank. Equivalent to memmove-up by `rows` rows over the whole window.
    mutating func slide(cells shift: Int) {
        if origin + shift + count > store.count {
            store.withUnsafeMutableBufferPointer { b in
                let base = b.baseAddress!
                memmove(base, base + origin, count * MemoryLayout<TerminalGridCell>.stride)
            }
            origin = 0
            // A scroll larger than the spare band (tall screen, or a big `CSI n S`) would still
            // overrun after sliding back; grow the band so the window always stays in bounds.
            if shift + count > store.count {
                store.append(contentsOf: repeatElement(.blank, count: shift + count - store.count))
            }
        }
        origin += shift
    }
}
