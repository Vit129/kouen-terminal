import Foundation
import Dispatch // DispatchTime: a monotonic clock for command-duration timing (explicit for Linux)

/// A headless terminal emulator: feed it PTY output bytes, query the screen via
/// `readGrid()`. It owns the parser, the primary + alternate screens, terminal modes,
/// and emits host-facing events (title, working directory, bell) and PTY responses
/// (DSR/DA) through closures.
///
/// This is the engine's public driver. The live Metal renderer and the headless
/// `kouen attach` compositor both build on it; `KouenGridTerminal` in
/// KouenTerminalKit is a thin wrapper that adapts it to the existing call sites.
///
/// PTY spawning, scrollback storage, and process lifecycle are NOT here — they are
/// daemon-owned. The emulator only consumes bytes and renders the viewport.
public final class TerminalEmulator: VTParserHandler {
    private var parser: VTParser!
    private let primary: TerminalScreen
    private let alternate: TerminalScreen
    private var current: TerminalScreen
    private var onAlternateScreen = false

    /// Terminal modes that the host queries to encode input correctly (Phase 6).
    public private(set) var modes = TerminalModes()

    public var cols: Int { current.cols }
    public var rows: Int { current.rows }

    // MARK: Host callbacks

    /// Window/tab title (OSC 0 / OSC 2).
    public var onTitleChange: ((String) -> Void)?
    /// Reported working directory (OSC 7).
    public var onWorkingDirectoryChange: ((String) -> Void)?
    /// Terminal bell (BEL / `\a`).
    public var onBell: (() -> Void)?
    /// A shell command finished (OSC 133 `D`), with how long it ran (since the `C`/`B` mark) and
    /// its exit code. Drives the "long command finished in an unfocused window" notification.
    public var onCommandFinished: ((_ duration: TimeInterval, _ exitCode: Int?) -> Void)?
    /// Clipboard text set by a program via OSC 52 (already base64-decoded). The
    /// consumer gates this on the `set-clipboard` option before writing the system
    /// pasteboard; the engine only decodes.
    public var onSetClipboard: ((String) -> Void)?
    /// Bytes the terminal must write back to the PTY (DSR cursor report, DA, etc.).
    public var onResponse: ((Data) -> Void)?
    /// Suppresses `onResponse` while replaying persisted scrollback so historical terminal
    /// queries (XTVERSION/DA1/DECRQM/OSC color) never inject stale replies into a live shell.
    private var suppressResponses = false

    // MARK: Terminal identity (XTVERSION / secondary DA)
    //
    // Capability-detecting tools probe for the terminal's identity. The host sets these from the
    // `terminal-identity` option (KouenCore `TerminalIdentity`) — the engine is dependency-free,
    // so it carries plain values rather than reaching for the version constant. Mutated only on
    // the emulator's serial queue (host calls go through `emulatorState.sync`).

    /// Name reported in the XTVERSION reply (`DCS > | <name> <version> ST`).
    public var terminalName: String = "Kouen"
    /// Version text reported in the XTVERSION reply.
    public var terminalVersion: String = ""
    /// Numeric firmware field of the secondary-DA reply (`CSI > 1 ; n ; 0 c`).
    public var secondaryDAVersion: Int = 0
    /// Resolves the terminal's current colors so the engine can answer OSC 10/11/12/4 *queries*
    /// (e.g. a TUI reading the background to pick a light/dark theme). The host supplies it from
    /// the resolved theme; nil roles get no reply.
    public var colorProvider: ((TerminalColorRole) -> (r: UInt8, g: UInt8, b: UInt8)?)?
    /// Desktop notification requested by a program (OSC 9 = `(nil, body)`; OSC 777 =
    /// `(title, body)`). The host routes it to the system notification path.
    public var onNotification: ((_ title: String?, _ body: String) -> Void)?
    /// ConEmu progress report (OSC 9;4) — `ESC ] 9 ; 4 ; <state> ; <value> ST`. Emitted by
    /// Claude Code 2.0+, amp, zig build, systemd, … while they work. Like Ghostty, any
    /// `9;4;…` payload is always a progress report, never a notification (the accepted
    /// iTerm2 OSC 9 collision). The host drives its working indicator from this.
    public var onProgress: ((TerminalProgressReport) -> Void)?
    /// Mouse pointer shape requested via OSC 22 (e.g. `text`, `pointer`, `default`); nil clears.
    public var onPointerShapeChange: ((String?) -> Void)?
    /// OSC 7735 — Kouen-specific: open the given absolute path in the sidebar file viewer.
    public var onOpenFile: ((String) -> Void)?
    /// OSC 7736 — Kouen-specific: scroll/highlight the given absolute path in the sidebar file
    /// tree, without opening a viewer tab (e.g. `kouen cat`/`view` printing inline).
    public var onRevealFile: ((String) -> Void)?
    /// OSC 26 — Kouen agent protocol: `identity=<kind>;status=<activity>[;prompt=<url-encoded>]`.
    /// Fired when an agent process emits its status into the PTY stream.
    public var onAgentStatus: ((_ identity: String?, _ status: String, _ prompt: String?) -> Void)?
    /// Last OSC-22 pointer shape (nil = terminal default). Surfaced for hosts that prefer polling.
    public private(set) var pointerShape: String?
    /// When the current command started running (OSC 133 `C`/`B`), for command-duration timing.
    /// A MONOTONIC timestamp, not wall-clock `Date`: command duration is an elapsed interval, and a
    /// wall-clock step (NTP/DST/manual change) between C and D would make it negative (suppressing a
    /// long-command notification) or inflated (firing a spurious one).
    private var commandStartedAt: DispatchTime?
    private var interruptedWithSynchronizedOutput = false
    /// Blocks (command + output, OSC 133 `C`→`D`), decoupled from scrollback so they survive
    /// `dropHistoryHead` eviction. See `commandText(atPromptLine:)`.
    private let blockStore = TerminalBlockStore()
    /// Absolute buffer line of the most recent OSC 133 `A`, captured for the block that begins
    /// at the next `C` — mirrors `commandStartedAt`'s role of bridging two OSC events.
    private var pendingBlockPromptLine: Int?

    /// Active character set per designation slot (`ESC ( …` / `ESC ) …`). DEC special graphics
    /// turns letters into line-drawing glyphs; ASCII is the default. `glUsesG1` is toggled by
    /// SO (invoke G1) / SI (invoke G0).
    private enum Charset { case ascii, decSpecialGraphics }
    private var g0: Charset = .ascii
    private var g1: Charset = .ascii
    private var glUsesG1 = false

    /// In-flight Kitty graphics chunk reassembly, keyed by image id. The first chunk carries the
    /// control keys (format/dims); later chunks append payload until `m=0`.
    private var kittyPending: [Int: (command: KittyGraphicsCommand, payload: [UInt8])] = [:]
    var kittyStorageByteLimit = 64 << 20
    private let maxKittyPendingBytes = 32 << 20
    /// The per-image byte cap bounds one in-flight transfer, but image ids are free integers —
    /// a hostile stream can open many distinct ids that each send `m=1` and never finish. Cap the
    /// count of concurrently-reassembling images so the dictionary can't grow without bound.
    private let maxKittyPendingImages = 64

    /// Kitty `a=t` transmit-only images, keyed by the client's `i=` id, awaiting a later `a=p`
    /// place-by-id — decoded pixels, not yet displayed. Distinct from `TerminalScreen`'s own
    /// `nextImageID`, which is a renderer/eviction handle with no protocol meaning.
    private var kittyTransmittedImages: [Int: DecodedImage] = [:]
    /// Maps a client image id to the internal placement ids it has produced (via `a=T` or `a=p`),
    /// so `a=d` can delete them. ponytail: assumes all placements for one image id live on the
    /// SAME screen (`current` at delete time) — a placement created on the alternate screen then
    /// deleted after switching back to primary won't be found. Real kitty ties image storage to
    /// the terminal, not a specific screen buffer; fixing this fully means threading screen
    /// identity through the map, deferred until a real client hits it.
    private var kittyPlacementIDsByImageID: [Int: [Int]] = [:]
    private let maxKittyTransmittedImages = 64
    /// `U=1` images, mirrored into both screens so either can resolve its placeholder cells.
    private var kittyVirtualImages: [Int: KittyPlaceholders.VirtualImage] = [:]
    /// Negative so a virtual placement never collides with a screen's own placement ids.
    private var nextKittyVirtualID = -1
    private var kittyPendingKey = 0

    public init(cols: Int, rows: Int) {
        let c = max(1, cols)
        let r = max(1, rows)
        primary = TerminalScreen(cols: c, rows: r, recordsHistory: true)
        alternate = TerminalScreen(cols: c, rows: r)
        current = primary
        parser = VTParser(handler: self)
    }

    /// Scrollback lines available on the current screen (0 on the alternate screen).
    public var historyCount: Int { current.historyCount }

    /// Whether the alternate screen is active (full-screen TUIs like less/vim). The surface
    /// view uses this to synthesize arrow keys for the scroll wheel — the alternate screen
    /// has no scrollback to scroll.
    public var isAlternateScreenActive: Bool { onAlternateScreen }

    /// Cap on retained primary-screen scrollback.
    public var maxScrollbackLines: Int {
        get { primary.maxHistoryLines }
        set { primary.maxHistoryLines = max(0, newValue) }
    }

    /// Immediately drop any scrollback lines that exceed `maxScrollbackLines`.
    /// Normally the cap is enforced lazily on the next scroll; call this on memory pressure
    /// to release memory from inactive sessions without waiting for new output.
    public func trimScrollbackNow() { primary.enforceHistoryCap() }

    /// Read the viewport scrolled `offset` lines up into scrollback (0 = live bottom).
    public func readGrid(scrollbackOffset offset: Int) -> TerminalGridSnapshot {
        current.snapshot(scrollbackOffset: offset)
    }

    // MARK: - Input

    public func feed(_ data: Data) { parser.feed(data) }
    public func feed(_ bytes: [UInt8]) { parser.feed(bytes) }
    public func feed(_ text: String) { parser.feed(Array(text.utf8)) }

    /// Feed historical scrollback bytes with terminal query responses suppressed.
    public func feedReplaying(_ data: Data) {
        let previous = suppressResponses
        suppressResponses = true
        defer { suppressResponses = previous }
        parser.feed(data)
    }

    /// Feed historical scrollback text with terminal query responses suppressed.
    public func feedReplaying(_ text: String) {
        feedReplaying(Data(text.utf8))
    }

    /// Reference seam: feed bytes one at a time through the per-byte scalar path, bypassing the
    /// printable-ASCII run fast path that `feed` uses. Public so the (non-`@testable`) benchmark
    /// target can A/B the run path against the scalar baseline; equivalence tests use it too. Not
    /// part of the normal input API — production code should always use `feed`.
    public func feedScalarwise(_ bytes: [UInt8]) { parser.feedScalarwise(bytes) }

    public var isLiveResizing = false

    public func resize(cols: Int, rows: Int) {
        primary.resize(cols: cols, rows: rows, isLiveResizing: isLiveResizing)
        alternate.resize(cols: cols, rows: rows, isLiveResizing: isLiveResizing)
    }

    /// Test-only seam: resize routing the primary screen through the general reflow path even when
    /// the width is unchanged, so `ReflowFastPathTests` can A/B the width-unchanged fast path
    /// against the authoritative reflow. Not used in production (`resize` picks the fast path).
    func resizeForcingFullReflow(cols: Int, rows: Int) {
        primary.resize(cols: cols, rows: rows, forceFullReflow: true)
        alternate.resize(cols: cols, rows: rows, forceFullReflow: true)
    }

    /// Cheap, non-mutating preview of the primary-screen viewport after a hypothetical reflow to
    /// `cols × rows` — for live re-wrap during a resize drag while the authoritative history-wide
    /// reflow and PTY `SIGWINCH` are deferred to drag-end. O(visible content), not O(history).
    /// Byte-identical to `resize(...)`'s resulting viewport (proven by `ReflowPreviewTests`).
    /// Returns nil on the alternate screen (full-screen TUIs redraw on `SIGWINCH`; no live reflow).
    public func previewViewportReflow(cols: Int, rows: Int) -> TerminalGridSnapshot? {
        guard !onAlternateScreen else { return nil }
        let preview = primary.previewViewportReflow(toCols: cols, rows: rows)
        return TerminalGridSnapshot(
            cols: max(1, cols), rows: max(1, rows), cells: preview.cells,
            // Honor DECTCEM — a program that hid its cursor must not see it flash
            // back during the drag preview.
            cursor: TerminalCursor(row: preview.cursorRow, col: preview.cursorCol, visible: primary.cursorVisible)
        )
    }

    public func readGrid() -> TerminalGridSnapshot {
        current.snapshot()
    }

    /// Which viewport rows of the current screen changed since the last call, so a renderer can
    /// rebuild only those rows. Resets the accumulator: each change is reported exactly once.
    /// Reports `full` for screen-wide changes (clear/resize/reset/alternate-screen switch) and
    /// `cursorOnly` when the only change was the cursor moving. Always reflects the *live*
    /// viewport; callers showing scrollback should rebuild fully instead.
    public func consumeDamage() -> TerminalDamage {
        current.consumeDamage()
    }

    /// Total lines addressable by copy-mode / scrollback navigation on the current screen
    /// (retained history + the live viewport rows). 0 history on the alternate screen.
    public var bufferLineCount: Int { current.bufferLineCount }

    /// One line in copy-mode view space (`[history ++ viewport]`, 0 = oldest), padded to
    /// the current width. O(cols) random access — for copy-mode motion/search.
    public func bufferLine(_ index: Int) -> [TerminalGridCell] { current.bufferLine(index) }

    /// Whether virtual line `index` ended in a soft autowrap onto `index + 1`.
    public func isBufferLineWrapped(_ index: Int) -> Bool { current.bufferLineWrapped(index) }

    /// OSC 133 shell-prompt rows in copy-mode view space (`[history ++ viewport]`), oldest
    /// first — drives jump-to-previous/next-prompt. Empty without shell integration.
    public var promptRows: [Int] { current.promptRows() }

    /// The OSC 133 semantic mark on a copy-mode-space line, or nil.
    public func mark(atBufferLine index: Int) -> SemanticMark? { current.mark(atBufferLine: index) }

    /// The block (command text, output line range, exit code) whose prompt is at buffer line
    /// `line`, or nil if that prompt's shell doesn't emit OSC 133 `C` yet (e.g. bash panes) or
    /// the block hasn't started. `command` is exact (the shell's own preexec hook), never a
    /// screen-scrape guess.
    public func block(atPromptLine line: Int) -> TerminalBlock? { blockStore.block(atPromptLine: line) }

    /// The most recently *finished* block, if any — what `kouenGetLastBlock` (F3) reads.
    public var lastBlock: TerminalBlock? { blockStore.lastFinishedBlock }

    /// A specific block by id (`TerminalBlock.id`, stable for the pane's lifetime).
    public func block(id: Int) -> TerminalBlock? { blockStore.block(id: id) }

    /// Every captured block for this pane, oldest first (P38 Phase C thread view). Includes the
    /// current unfinished block if one is open (`outputEndLine == nil`). Note: `promptLine`/output
    /// ranges are physical-row indices that are NOT rebased after scrollback history eviction —
    /// a block far enough back may point at a row that's since scrolled out; callers jumping to
    /// a block must clamp (see `KouenTerminalSurfaceView.jumpToBlock`).
    public var blocks: [TerminalBlock] { blockStore.blocks }

    /// The full buffer as plain-text lines for `capture-pane`. `joinWrapped` (tmux `-J`)
    /// joins soft-wrapped physical rows into their logical line.
    public func captureLines(joinWrapped: Bool) -> [String] { current.captureLines(joinWrapped: joinWrapped) }

    /// Plain-text lines for a `[history ++ viewport]` physical-row range (inclusive), e.g. a
    /// `TerminalBlock`'s `outputStartLine...outputEndLine` — always unwrapped rows, since a
    /// block's stored indices are physical and joining would desync them.
    public func captureLines(fromLine start: Int, toLine end: Int) -> [String] {
        let all = current.captureLines(joinWrapped: false)
        guard start >= 0, end >= start, end < all.count else { return [] }
        return Array(all[start ... end])
    }

    // MARK: - VTParserHandler

    func parserPrint(_ scalar: UInt32) {
        // Translate through the DEC special-graphics table when that charset is invoked into GL,
        // so `lqqk`-style line drawing renders via the existing procedural box-drawing path.
        let active = glUsesG1 ? g1 : g0
        current.print(active == .decSpecialGraphics ? DECSpecialGraphics.map(scalar) : scalar)
    }

    /// Run-batched printable-ASCII path: route a contiguous ASCII run to the screen's batched
    /// `printASCIIRun` (build the cell template once, fill a row in a tight loop). Only valid when
    /// the active charset is ASCII — under DEC special graphics each byte needs the per-codepoint
    /// translation `parserPrint` does, so we fall back to scalar replay there. Byte-for-byte
    /// equivalent to repeated `parserPrint`, which is what `AsciiFastPathTests` proves.
    func parserPrintRun(_ bytes: UnsafeBufferPointer<UInt8>) {
        let active = glUsesG1 ? g1 : g0
        if active == .decSpecialGraphics {
            for b in bytes { current.print(DECSpecialGraphics.map(UInt32(b))) }
        } else {
            current.printASCIIRun(bytes)
        }
    }

    /// Run-batched printable codepoint path (ASCII + decoded UTF-8): route the run to the screen's
    /// batched `printCodepointRun` (template once, width per scalar, row marked once). Under DEC
    /// special graphics each scalar needs the per-codepoint translation `parserPrint` applies, so
    /// fall back to scalar replay there — byte-for-byte equivalent to repeated `parserPrint`, which
    /// `CodepointRunFastPathTests` proves.
    func parserPrintCodepointRun(_ codepoints: UnsafeBufferPointer<UInt32>) {
        let active = glUsesG1 ? g1 : g0
        if active == .decSpecialGraphics {
            for cp in codepoints { current.print(DECSpecialGraphics.map(cp)) }
        } else {
            current.printCodepointRun(codepoints)
        }
    }

    func parserExecute(_ control: UInt8) {
        switch control {
        case 0x07: onBell?()                 // BEL
        case 0x08: current.backspace()       // BS
        case 0x09: current.tab()             // HT
        case 0x0A, 0x0B, 0x0C: current.lineFeed() // LF, VT, FF
        case 0x0D: current.carriageReturn()  // CR
        case 0x0E: glUsesG1 = true           // SO / LS1 — invoke G1 into GL
        case 0x0F: glUsesG1 = false          // SI / LS0 — invoke G0 into GL
        default: break
        }
    }

    func parserESC(final: UInt8, intermediates: [UInt8]) {
        // Charset designation: `ESC ( <f>` designates G0, `ESC ) <f>` designates G1. `f` = `0`
        // selects DEC special graphics (line drawing); anything else (incl. `B`) is ASCII.
        if intermediates == [0x28] || intermediates == [0x29] {
            let charset: Charset = (final == 0x30) ? .decSpecialGraphics : .ascii
            if intermediates == [0x28] { g0 = charset } else { g1 = charset }
            return
        }
        // Other intermediate sequences are accepted but not acted on.
        guard intermediates.isEmpty else { return }
        switch final {
        case 0x48: current.setTabStop()      // HTS — set a tab stop at the cursor column
        case 0x44: current.lineFeed()        // IND — Index
        case 0x45: current.carriageReturn(); current.lineFeed() // NEL
        case 0x4D: current.reverseLineFeed() // RI — Reverse Index
        case 0x37: current.saveCursor()      // DECSC
        case 0x38: current.restoreCursor()   // DECRC
        case 0x63: fullReset()               // RIS
        case 0x3D: modes.keypadApplication = true   // DECKPAM
        case 0x3E: modes.keypadApplication = false  // DECKPNM
        default: break
        }
    }

    func parserCSI(final: UInt8, params: CSIParams, intermediates: [UInt8], isPrivate: Bool, privateMarker: UInt8?) {
        // Most control functions use one value per parameter (the first sub-parameter of each
        // group); the `arg`/`argRaw` helpers read those directly off the borrowed view. SGR is the
        // exception — it needs the full groups (for `4:3` underline styles and colon-form colors).
        if isPrivate {
            // Private modes (DECSET/DECRST, Kitty keyboard, XTMODKEYS) are rare and off the
            // throughput hot path; materialize a small flat array just for them so the existing
            // private-mode handlers stay unchanged.
            var flat = [Int]()
            flat.reserveCapacity(params.count)
            for g in 0 ..< params.count { flat.append(params.first(g)) }
            handlePrivateMode(final: final, intermediates: intermediates, params: flat, marker: privateMarker)
            return
        }
        // DECSCUSR — `CSI Ps SP q` (intermediate space) sets the cursor shape/blink.
        if intermediates == [0x20], final == 0x71 {
            current.setCursorStyle(argRaw(params, 0, 0))
            return
        }
        guard intermediates.isEmpty else { return }
        switch final {
        case 0x41: current.moveCursorRelative(dRow: -arg(params, 0, 1), dCol: 0) // CUU
        case 0x42: current.moveCursorRelative(dRow: arg(params, 0, 1), dCol: 0)  // CUD
        case 0x43: current.moveCursorRelative(dRow: 0, dCol: arg(params, 0, 1))  // CUF
        case 0x44: current.moveCursorRelative(dRow: 0, dCol: -arg(params, 0, 1)) // CUB
        case 0x45: cursorNextLine(arg(params, 0, 1))   // CNL
        case 0x46: cursorPrevLine(arg(params, 0, 1))   // CPL
        case 0x47: current.moveCursorCol(arg(params, 0, 1) - 1) // CHA
        case 0x48, 0x66: // CUP / HVP
            current.moveCursor(row: arg(params, 0, 1) - 1, col: arg(params, 1, 1) - 1)
        case 0x4A: current.eraseInDisplay(mode: argRaw(params, 0, 0)) // ED
        case 0x4B: current.eraseInLine(mode: argRaw(params, 0, 0))    // EL
        case 0x4C: current.insertLines(arg(params, 0, 1))   // IL
        case 0x4D: current.deleteLines(arg(params, 0, 1))   // DL
        case 0x40: current.insertCharacters(arg(params, 0, 1)) // ICH
        case 0x50: current.deleteCharacters(arg(params, 0, 1)) // DCH
        case 0x58: current.eraseCharacters(arg(params, 0, 1))  // ECH
        case 0x53: current.scrollUp(arg(params, 0, 1))   // SU
        case 0x54: current.scrollDown(arg(params, 0, 1)) // SD
        case 0x64: current.moveCursorRow(arg(params, 0, 1) - 1) // VPA
        case 0x6D: current.applySGR(params)            // SGR
        case 0x72: setScrollRegion(params)             // DECSTBM
        case 0x73: current.saveCursor()                // ANSI save cursor
        case 0x75: current.restoreCursor()             // ANSI restore cursor
        case 0x6E: deviceStatusReport(argRaw(params, 0, 0)) // DSR
        case 0x63: deviceAttributes()                  // DA
        case 0x67: // TBC — `CSI g` clear tab at cursor; `CSI 3 g` clear all
            argRaw(params, 0, 0) == 3 ? current.clearAllTabStops() : current.clearTabStop()
        case 0x49: current.cursorForwardTabs(arg(params, 0, 1))  // CHT — forward N tab stops
        case 0x5A: current.cursorBackwardTabs(arg(params, 0, 1)) // CBT — back N tab stops
        default: break
        }
    }

    func parserDCS(_ data: [UInt8]) {
        // Sixel images arrive as DCS `… q …`. Decode + place (A2/A3).
        guard data.contains(0x71) /* 'q' */, let image = SixelDecoder.decode(data) else { return }
        placeImage(image, z: 0)
    }

    func parserAPC(_ data: [UInt8]) {
        // Kitty graphics protocol (`G …`). Reassemble chunks, then decode + place.
        guard let command = KittyGraphicsCommand.parse(data) else { return }
        handleKittyGraphics(command)
    }

    // MARK: - Inline images

    /// Decoded pixels for a placed image (queried by the renderer on the main thread).
    public func image(for id: Int) -> DecodedImage? { current.image(for: id) }

    /// Set by the host so an image's cell footprint + cursor advance match the real cell size.
    public func setCellPixelSize(width: Int, height: Int) {
        for screen in [primary, alternate] {
            screen.cellPixelWidth = max(1, width)
            screen.cellPixelHeight = max(1, height)
        }
    }

    @discardableResult
    private func placeImage(_ image: DecodedImage, cols: Int = 0, rows: Int = 0, z: Int = 0) -> Int {
        current.placeImage(image, cols: cols, rows: rows, z: z)
    }

    private var kittyRetainedBytes: Int {
        kittyPending.values.reduce(0) { $0 + $1.payload.count }
            + kittyTransmittedImages.values.reduce(0) { $0 + $1.rgba.count }
            + kittyVirtualImages.values.reduce(0) { $0 + $1.image.rgba.count }
    }

    /// False when the storage budget can't hold the image.
    private func addKittyVirtualImage(_ image: DecodedImage, _ cmd: KittyGraphicsCommand) -> Bool {
        let id = cmd.imageID
        removeKittyVirtualImage(id)
        if kittyVirtualImages.count >= maxKittyTransmittedImages
            || image.rgba.count > kittyStorageByteLimit - kittyRetainedBytes {
            for old in Array(kittyVirtualImages.keys) { removeKittyVirtualImage(old) }
        }
        guard image.rgba.count <= kittyStorageByteLimit - kittyRetainedBytes else { return false }
        let cellWidth = current.cellPixelWidth
        let cellHeight = current.cellPixelHeight
        let virtual = KittyPlaceholders.VirtualImage(
            placementID: nextKittyVirtualID, image: image,
            cols: cmd.cols > 0 ? cmd.cols : max(1, (image.pixelWidth + cellWidth - 1) / cellWidth),
            rows: cmd.rows > 0 ? cmd.rows : max(1, (image.pixelHeight + cellHeight - 1) / cellHeight))
        nextKittyVirtualID -= 1
        kittyVirtualImages[id] = virtual
        for screen in [primary, alternate] { screen.setVirtualImage(virtual, kittyID: id) }
        return true
    }

    private func removeKittyVirtualImage(_ id: Int) {
        guard kittyVirtualImages.removeValue(forKey: id) != nil else { return }
        for screen in [primary, alternate] { screen.setVirtualImage(nil, kittyID: id) }
    }

    private func handleKittyGraphics(_ cmd: KittyGraphicsCommand) {
        // Only direct data is read. Reading a path or shared memory named by terminal output is a
        // file-disclosure risk, so refuse it and let the client fall back to `t=d`.
        if let medium = cmd.keys["t"], medium != "d" {
            respondKitty(cmd, message: "EINVAL:unsupported transmission medium", isError: true)
            return
        }
        // Continuation chunks may carry only `m`: they belong to the transmission in flight.
        let continues = cmd.keys["i"] == nil && kittyPending[kittyPendingKey] != nil
        let key = continues ? kittyPendingKey : cmd.imageID
        if cmd.moreChunks {
            kittyPendingKey = key
            guard cmd.payload.count <= kittyStorageByteLimit - kittyRetainedBytes else {
                respondKitty(cmd, message: "ENOMEM:kitty storage budget exceeded", isError: true)
                return
            }
            if var pending = kittyPending[key] {
                // Bound total reassembly memory, but KEEP the entry (with its first chunk's control
                // keys) so the final chunk still resolves the original dims/format. Append only up
                // to the cap and drop the overflow — nilling the entry here would make a later final
                // chunk decode as a fresh, dimensionless image and silently fail to place.
                let remaining = maxKittyPendingBytes - pending.payload.count
                if remaining > 0 {
                    pending.payload.append(contentsOf: cmd.payload.prefix(remaining))
                    kittyPending[key] = pending
                }
            } else {
                // New in-flight image: drop all pending reassembly if we're at the id cap, so a
                // flood of never-finished `m=1` chunks under distinct ids can't grow the map.
                if kittyPending.count >= maxKittyPendingImages { kittyPending.removeAll() }
                var control = cmd
                control.payload = [] // Don't retain a second copy when later chunks trigger COW.
                kittyPending[key] = (control, Array(cmd.payload.prefix(maxKittyPendingBytes)))
            }
            return
        }
        // Final chunk: combine with any accumulated chunks (whose first command holds the control).
        let base: KittyGraphicsCommand
        var payload: [UInt8]
        if let pending = kittyPending.removeValue(forKey: key) {
            base = pending.command
            payload = pending.payload
            guard cmd.payload.count <= maxKittyPendingBytes - payload.count,
                  cmd.payload.count <= kittyStorageByteLimit - kittyRetainedBytes - payload.count else {
                respondKitty(base, message: "ENOMEM:kitty storage budget exceeded", isError: true)
                return
            }
            payload.append(contentsOf: cmd.payload)
        } else {
            base = cmd
            payload = cmd.payload
        }

        switch base.action {
        case "T": // transmit + display
            guard let image = base.decode(base64Payload: payload) else {
                respondKitty(base, message: "EINVAL:could not decode image", isError: true)
                return
            }
            if base.keys["U"] == "1" {
                respondKittyVirtual(image, base)
                return
            }
            let placedID = placeImage(image, cols: base.cols, rows: base.rows, z: base.z)
            if base.keys["i"] != nil { kittyPlacementIDsByImageID[base.imageID, default: []].append(placedID) }
            respondKitty(base, message: "OK", isError: false)
        case "t": // transmit only — store for a later `a=p` place-by-id, don't display yet
            guard let image = base.decode(base64Payload: payload) else {
                respondKitty(base, message: "EINVAL:could not decode image", isError: true)
                return
            }
            guard base.keys["i"] != nil else {
                // No id given — nothing a later `a=p` could reference; per spec this is allowed
                // but pointless, so just acknowledge without storing.
                respondKitty(base, message: "OK", isError: false)
                return
            }
            let replacedBytes = kittyTransmittedImages[base.imageID]?.rgba.count ?? 0
            if kittyTransmittedImages.count >= maxKittyTransmittedImages
                || image.rgba.count > kittyStorageByteLimit - kittyRetainedBytes + replacedBytes {
                kittyTransmittedImages.removeAll() // same flood guard as kittyPending
            }
            let retainedReplacementBytes = kittyTransmittedImages[base.imageID]?.rgba.count ?? 0
            guard image.rgba.count <= kittyStorageByteLimit - kittyRetainedBytes + retainedReplacementBytes else {
                respondKitty(base, message: "ENOMEM:kitty storage budget exceeded", isError: true)
                return
            }
            kittyTransmittedImages[base.imageID] = image
            respondKitty(base, message: "OK", isError: false)
        case "p": // place-by-id — no payload, look up a previously transmitted image
            // An `a=T,U=1` image lives only in the virtual store, and may be placed again.
            let stored = kittyTransmittedImages[base.imageID] ?? kittyVirtualImages[base.imageID]?.image
            guard base.keys["i"] != nil, let image = stored else {
                respondKitty(base, message: "ENOENT:no image with that id", isError: true)
                return
            }
            if base.keys["U"] == "1" {
                respondKittyVirtual(image, base)
                return
            }
            let placedID = placeImage(image, cols: base.cols, rows: base.rows, z: base.z)
            kittyPlacementIDsByImageID[base.imageID, default: []].append(placedID)
            respondKitty(base, message: "OK", isError: false)
        case "d": // delete placements for an image id (not the full a/c/f/p/q/r/x/y/z deletion-mode matrix)
            guard base.keys["i"] != nil else { return }
            removeKittyVirtualImage(base.imageID)
            guard let placementIDs = kittyPlacementIDsByImageID.removeValue(forKey: base.imageID) else { return }
            for id in placementIDs { current.deleteImage(id: id) }
        case "q": // query — validate without storing or displaying anything
            if base.decode(base64Payload: payload) != nil {
                respondKitty(base, message: "OK", isError: false)
            } else {
                respondKitty(base, message: "EINVAL:could not decode image", isError: true)
            }
        default:
            break
        }
    }

    private func respondKittyVirtual(_ image: DecodedImage, _ cmd: KittyGraphicsCommand) {
        let stored = cmd.keys["i"] != nil && addKittyVirtualImage(image, cmd)
        respondKitty(cmd, message: stored ? "OK" : "ENOMEM:kitty storage budget exceeded", isError: !stored)
    }

    /// Kitty graphics response: `<ESC>_G<control>;<message><ESC>\`. Honors the client's `q`
    /// (quiet) flag: `q=1` suppresses OK responses (errors still sent), `q=2` suppresses both —
    /// getting this wrong is worse than saying nothing for some clients (real kitty semantics).
    private func respondKitty(_ cmd: KittyGraphicsCommand, message: String, isError: Bool) {
        let quiet = cmd.keys["q"].flatMap { Int($0) } ?? 0
        if isError, quiet >= 2 { return }
        if !isError, quiet >= 1 { return }
        var parts: [String] = []
        if let i = cmd.keys["i"] { parts.append("i=\(i)") }
        if let p = cmd.keys["p"] { parts.append("p=\(p)") }
        respond("\u{1b}_G\(parts.joined(separator: ","));\(message)\u{1b}\\")
    }

    /// iTerm2 inline image (`OSC 1337 ; File=…:<base64>`). width/height args may be cells (`N`),
    /// pixels (`Npx`), or percent (`N%`); only plain cell counts are honored here — pixel/percent
    /// fall back to the footprint computed from the image's pixels.
    private func handleITerm2Image(_ payload: String) {
        guard let parsed = ITerm2InlineImage.parse(Array(payload.utf8)) else { return }
        func cells(_ s: String?) -> Int {
            guard let s, !s.hasSuffix("px"), !s.hasSuffix("%"), let n = Int(s) else { return 0 }
            return n
        }
        placeImage(parsed.image, cols: cells(parsed.widthArg), rows: cells(parsed.heightArg), z: 0)
    }

    func parserOSC(_ data: [UInt8]) {
        guard let text = String(bytes: data, encoding: .utf8) else { return }
        guard let semi = text.firstIndex(of: ";") else { return }
        let code = String(text[text.startIndex ..< semi])
        let payload = String(text[text.index(after: semi)...])
        switch code {
        case "0", "2": onTitleChange?(payload)            // icon+title / title
        case "7": handleWorkingDirectoryOSC(payload)       // cwd as file:// URL
        case "8": handleHyperlinkOSC(payload)              // OSC 8 hyperlinks
        case "10": handleColorQuery(code: "10", role: .foreground, payload: payload)
        case "11": handleColorQuery(code: "11", role: .background, payload: payload)
        case "12": handleColorQuery(code: "12", role: .cursor, payload: payload)
        case "4": handlePaletteColorQuery(payload)         // OSC 4 ; index ; ?
        case "52": handleClipboardOSC(payload)             // clipboard set (OSC 52)
        case "9": handleOSC9(payload)                      // notification, or ConEmu progress (9;4)
        case "777": handleNotify777(payload)               // OSC 777 ; notify ; <title> ; <body>
        case "22": setPointerShape(payload)                // OSC 22 ; <shape> — mouse cursor shape
        case "133": handleSemanticPrompt(payload)          // OSC 133 ; A/B/C/D — shell integration
        case "1337": handleITerm2Image(payload)            // iTerm2 inline image (File=…)
        case "7735": onOpenFile?(payload)                  // Kouen: open file in sidebar viewer
        case "7736": onRevealFile?(payload)                // Kouen: reveal file in sidebar tree only
        case "26": handleAgentStatus(payload)              // Kouen OSC 26 agent protocol
        default: break
        }
    }

    /// OSC 9 carries two protocols: `9;4;<state>[;<value>]` is a ConEmu progress report;
    /// anything else is an iTerm2-style desktop notification with the payload as body.
    /// Ghostty parity: `9;4` always wins the collision (a notification can't start with "4;").
    private func handleOSC9(_ payload: String) {
        guard payload == "4" || payload.hasPrefix("4;") else {
            onNotification?(nil, payload)
            return
        }
        let parts = payload.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        // parts[0] == "4"; parts[1] = state; parts[2] = optional 0–100 value.
        guard parts.count >= 2, let raw = Int(parts[1]),
              let state = TerminalProgressReport.State(rawValue: raw)
        else { return } // unknown state: ignore (don't fall back to a notification)
        let value = parts.count >= 3 ? Int(parts[2]).map { max(0, min(100, $0)) } : nil
        onProgress?(TerminalProgressReport(state: state, value: value))
    }

    /// OSC 133 shell integration. `A` marks a prompt line, `D[;exit]`
    /// reports the finished command's status; `B` (command start) and `C` (output start) are the
    /// input/output delimiters. `C` additionally carries the exact command text (base64, our own
    /// extension — the shell's preexec hook knows the typed line verbatim, so nothing here is
    /// screen-scraped) and opens a `TerminalBlock`; `D` closes it. Purely informational: nothing
    /// is written back to the PTY, and a program that doesn't emit 133 is unaffected.
    private func handleSemanticPrompt(_ payload: String) {
        let parts = payload.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard let kind = parts.first?.first else { return }
        switch kind {
        case "A":
            // SIGINT can leave the interrupted program's redraw batch open.
            // Release it when the shell prompt arrives on the primary screen.
            if interruptedWithSynchronizedOutput, !onAlternateScreen {
                modes.synchronizedOutput = false
            }
            interruptedWithSynchronizedOutput = false
            current.markPromptStart()
            commandStartedAt = nil // new prompt: no command running yet
            pendingBlockPromptLine = current.historyCount + current.cursorRow
        case "B":
            // Prompt-end/input-start. Duration deliberately measures execution (C→D), not the
            // time the user spent typing — B alone still covers integrations that never emit C.
            commandStartedAt = .now()
        case "C":
            interruptedWithSynchronizedOutput = false
            commandStartedAt = .now()
            if let promptLine = pendingBlockPromptLine, parts.count >= 2,
               let command = Self.decodeBlockCommand(parts[1]) {
                blockStore.begin(
                    command: command, promptLine: promptLine,
                    outputStartLine: current.historyCount + current.cursorRow, startedAt: Date()
                )
            }
        case "D":
            let exitCode = parts.count >= 2 ? Int(parts[1]) : nil
            interruptedWithSynchronizedOutput = exitCode == 130 && modes.synchronizedOutput
            current.markCommandFinished(exit: exitCode)
            modes.resetForShellPrompt()
            blockStore.finish(
                outputEndLine: current.historyCount + current.cursorRow, exitCode: exitCode, finishedAt: Date()
            )
            if let started = commandStartedAt {
                // Monotonic elapsed seconds — never negative or clock-skewed.
                let elapsedNanos = DispatchTime.now().uptimeNanoseconds &- started.uptimeNanoseconds
                onCommandFinished?(Double(elapsedNanos) / 1_000_000_000, exitCode)
                commandStartedAt = nil
            }
        default: break
        }
    }

    /// Decodes `C`'s base64 command-text payload. Base64 (not raw text) because the command can
    /// contain `;`, which would otherwise collide with the OSC-133 field separator this same
    /// parser splits on.
    private static func decodeBlockCommand(_ base64: String) -> String? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// OSC 777 `notify;<title>;<body>`. Other 777 sub-commands are ignored.
    private func handleNotify777(_ payload: String) {
        let parts = payload.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.first == "notify", parts.count >= 2 else { return }
        let title = parts.count >= 3 ? parts[1] : nil
        let body = parts.count >= 3 ? parts[2] : parts[1]
        onNotification?(title, body)
    }

    /// OSC 26 `identity=<kind>;status=<activity>[;prompt=<url-encoded-text>]`.
    private func handleAgentStatus(_ payload: String) {
        var identity: String?
        var status: String?
        var prompt: String?
        for pair in payload.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "identity": identity = kv[1]
            case "status":   status   = kv[1]
            case "prompt":   prompt   = kv[1].removingPercentEncoding
            default: break
            }
        }
        guard let status else { return }
        onAgentStatus?(identity, status, prompt)
    }

    private func setPointerShape(_ shape: String) {
        let value = shape.isEmpty ? nil : shape
        guard value != pointerShape else { return }
        pointerShape = value
        onPointerShapeChange?(value)
    }

    /// OSC 10/11/12 `?`: report the current fg/bg/cursor color (8→16-bit, `rgb:RRRR/GGGG/BBBB`).
    /// A non-`?` payload is a *set*, which Kouen ignores — the theme owns the canvas colors.
    private func handleColorQuery(code: String, role: TerminalColorRole, payload: String) {
        guard payload.hasPrefix("?"), let rgb = colorProvider?(role) else { return }
        respond("\u{1b}]\(code);\(Self.xtermColor(rgb))\u{1b}\\")
    }

    /// OSC 4 `index ; ?`: report a palette color. A spec instead of `?` is a set (ignored).
    private func handlePaletteColorQuery(_ payload: String) {
        let parts = payload.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let index = Int(parts[0]), parts[1].hasPrefix("?"),
              let rgb = colorProvider?(.palette(index)) else { return }
        respond("\u{1b}]4;\(index);\(Self.xtermColor(rgb))\u{1b}\\")
    }

    /// xterm color reply form: each 8-bit channel widened to 16-bit (`v * 0x101`).
    private static func xtermColor(_ c: (r: UInt8, g: UInt8, b: UInt8)) -> String {
        func h(_ v: UInt8) -> String { String(format: "%04x", UInt16(v) &* 0x101) }
        return "rgb:\(h(c.r))/\(h(c.g))/\(h(c.b))"
    }

    // OSC 8 hyperlink registry: cell `hyperlinkID` → URL. Global across both screens.
    private var hyperlinks: [UInt32: String] = [:]
    private var hyperlinkKeys: [String: UInt32] = [:]
    private var nextHyperlinkID: UInt32 = 1

    /// Resolve a cell's `hyperlinkID` to its URL (nil for 0 / unknown).
    public func hyperlinkURL(id: UInt32) -> String? { id == 0 ? nil : hyperlinks[id] }

    /// OSC 8: `params ; URI` — open a hyperlink over subsequently-printed cells; an empty URI
    /// (`OSC 8 ; ; ST`) ends it. An `id=<name>` param lets split runs of the same link share an
    /// id (so a wrapped URL highlights as one).
    private func handleHyperlinkOSC(_ payload: String) {
        guard let semi = payload.firstIndex(of: ";") else { return }
        let params = payload[payload.startIndex ..< semi]
        let uri = String(payload[payload.index(after: semi)...])
        guard !uri.isEmpty else { current.setHyperlink(0); return }
        let explicitID = params.split(separator: ":").first { $0.hasPrefix("id=") }.map { String($0.dropFirst(3)) }
        let key = explicitID.map { "id=\($0)\u{1}\(uri)" } ?? "uri=\(uri)"
        let id: UInt32
        if let existing = hyperlinkKeys[key] {
            id = existing
        } else {
            // Bound the registry against hostile floods of unique links.
            if hyperlinks.count >= 16_384 { hyperlinks.removeAll(); hyperlinkKeys.removeAll(); nextHyperlinkID = 1 }
            id = nextHyperlinkID
            nextHyperlinkID &+= 1
            hyperlinks[id] = uri
            hyperlinkKeys[key] = id
        }
        current.setHyperlink(id)
    }

    /// OSC 52: `Pc ; Pd` where `Pd` is base64 text to copy (or `?` to query). We
    /// support *setting* the clipboard; a query is ignored (the engine never blocks
    /// on a pasteboard read). The consumer honors the `set-clipboard` option.
    private func handleClipboardOSC(_ payload: String) {
        guard let semi = payload.firstIndex(of: ";") else { return }
        let encoded = String(payload[payload.index(after: semi)...])
        guard encoded != "?", !encoded.isEmpty,
              let data = Data(base64Encoded: encoded),
              let text = String(data: data, encoding: .utf8)
        else { return }
        onSetClipboard?(text)
    }

    // MARK: - Helpers

    /// Parameter at `index` (first sub-parameter of group `index`), treating absent/zero as
    /// `defaultValue` (for 1-based counts).
    private func arg(_ params: CSIParams, _ index: Int, _ defaultValue: Int) -> Int {
        guard index < params.count else { return defaultValue }
        let v = params.first(index)
        return v == 0 ? defaultValue : v
    }

    /// Parameter at `index` with a literal default (for modes where 0 is meaningful).
    private func argRaw(_ params: CSIParams, _ index: Int, _ defaultValue: Int) -> Int {
        guard index < params.count else { return defaultValue }
        return params.first(index)
    }

    // CNL/CPL are cursor moves, not scrolls: ECMA-48 / xterm clamp them to the page exactly
    // like CUD/CUU (which `moveCursorRelative` already does), so they never scroll the region.
    // The old loop-of-lineFeed form both diverged from that and let `\e[65535E` spin 65k scrolls.
    private func cursorNextLine(_ n: Int) {
        current.moveCursorRelative(dRow: max(1, n), dCol: 0)
        current.carriageReturn()
    }

    private func cursorPrevLine(_ n: Int) {
        current.moveCursorRelative(dRow: -max(1, n), dCol: 0)
        current.carriageReturn()
    }

    private func setScrollRegion(_ params: CSIParams) {
        let top = arg(params, 0, 1) - 1
        // Use the bounds-safe accessor for both branches (no direct indexing).
        let rawBottom = argRaw(params, 1, 0)
        let bottom = rawBottom == 0 ? rows - 1 : rawBottom - 1
        current.setScrollRegion(top: top, bottom: bottom)
    }

    private func handlePrivateMode(final: UInt8, intermediates: [UInt8], params: [Int], marker: UInt8?) {
        // Kitty keyboard protocol — `CSI u` with a private introducer (push/pop/set/query).
        if final == 0x75, intermediates.isEmpty {
            handleKittyKeyboard(marker: marker, params: params)
            return
        }
        // modifyOtherKeys (XTMODKEYS) — `CSI > 4 ; n m`.
        if final == 0x6D, marker == 0x3E, params.first == 4 {
            modes.modifyOtherKeys = params.count > 1 ? params[1] : 0
            return
        }
        // XTVERSION — `CSI > q`: reply `DCS > | <name> <version> ST`. Capability-detecting tools
        // (Claude Code) read this to confirm which terminal they're in. Must live here: the
        // private `>` marker means a `q`/`c` final never reaches the main `switch final` (the
        // `isPrivate` early-return in `parserCSI` routes it straight to us).
        if final == 0x71, marker == 0x3E, intermediates.isEmpty {
            // No trailing space when the version is empty — strict DCS parsers choke on it.
            let versionPart = terminalVersion.isEmpty ? "" : " \(terminalVersion)"
            respond("\u{1b}P>|\(terminalName)\(versionPart)\u{1b}\\")
            return
        }
        // Secondary DA — `CSI > c`: reply `CSI > 1 ; <version> ; 0 c` (VT220-class, firmware n).
        if final == 0x63, marker == 0x3E, intermediates.isEmpty {
            respond("\u{1b}[>1;\(secondaryDAVersion);0c")
            return
        }
        // DECRQM: `CSI ? Ps $ p` — report a private mode's current state.
        if final == 0x70, intermediates == [0x24] { // '$' then 'p'
            for p in params { reportPrivateMode(p) }
            return
        }
        let set = (final == 0x68) // 'h' set, 'l' reset
        guard final == 0x68 || final == 0x6C else { return }
        for p in params {
            switch p {
            case 7: current.autowrap = set                 // DECAWM autowrap
            case 25: current.cursorVisible = set           // DECTCEM cursor visibility
            case 1000: modes.mouseClick = set              // X10/normal mouse
            case 1002: modes.mouseDrag = set               // button-event tracking
            case 1003: modes.mouseAny = set                // any-event tracking
            case 1005: modes.mouseUTF8 = set               // UTF-8 extended coordinates (legacy)
            case 1006: modes.mouseSGR = set                // SGR extended coordinates
            case 1004: modes.focusReporting = set          // focus in/out reporting
            case 1007: modes.alternateScroll = set         // wheel → arrows on alt screen
            case 2004: modes.bracketedPaste = set          // bracketed paste
            case 2026:
                modes.synchronizedOutput = set
                interruptedWithSynchronizedOutput = false
            case 1: modes.cursorKeysApplication = set      // DECCKM
            case 47, 1047: switchAlternate(set, clearOnEnter: true, saveCursor: false)
            case 1049: switchAlternate(set, clearOnEnter: true, saveCursor: true)
            default: break
            }
        }
    }

    /// DECRPM reply `CSI ? Ps ; Pm $ y` — Pm: 0 not recognized, 1 set, 2 reset. Lets a program
    /// detect support (e.g. `?2026$p` for synchronized output) before using it.
    ///
    /// Modes 2026/2027 are skipped: probing programs query them at shell startup, before the
    /// tty is in raw mode, so the reply gets echoed back as literal text by the line editor
    /// (matches the behavior of terminals that simply don't implement DECRPM for these modes).
    private func reportPrivateMode(_ p: Int) {
        if p == 2026 || p == 2027 { return }
        let state: Int
        switch p {
        case 7: state = current.autowrap ? 1 : 2
        case 25: state = current.cursorVisible ? 1 : 2
        case 1000: state = modes.mouseClick ? 1 : 2
        case 1002: state = modes.mouseDrag ? 1 : 2
        case 1003: state = modes.mouseAny ? 1 : 2
        case 1005: state = modes.mouseUTF8 ? 1 : 2
        case 1006: state = modes.mouseSGR ? 1 : 2
        case 1004: state = modes.focusReporting ? 1 : 2
        case 1007: state = modes.alternateScroll ? 1 : 2
        case 2004: state = modes.bracketedPaste ? 1 : 2
        case 1: state = modes.cursorKeysApplication ? 1 : 2
        default: state = 0 // not recognized
        }
        respond("\u{1b}[?\(p);\(state)$y")
    }

    /// Kitty keyboard protocol control, dispatched by the private introducer:
    /// `>` push flags, `<` pop N levels, `=` set flags with a mode, `?` query current flags.
    private func handleKittyKeyboard(marker: UInt8?, params: [Int]) {
        switch marker {
        case 0x3E: // '>' — push flags
            let flags = UInt8(truncatingIfNeeded: params.first ?? 0)
            if modes.kittyKeyboardStack.count < 32 { modes.kittyKeyboardStack.append(flags) }
        case 0x3C: // '<' — pop N levels (default 1)
            let n = max(1, params.first ?? 1)
            modes.kittyKeyboardStack.removeLast(min(n, modes.kittyKeyboardStack.count))
        case 0x3D: // '=' — set flags on the active level; mode 1 replace, 2 set bits, 3 clear bits
            let flags = UInt8(truncatingIfNeeded: params.first ?? 0)
            let mode = params.count > 1 ? params[1] : 1
            let current = modes.kittyKeyboardStack.last ?? 0
            let next: UInt8
            switch mode {
            case 2: next = current | flags
            case 3: next = current & ~flags
            default: next = flags
            }
            if modes.kittyKeyboardStack.isEmpty { modes.kittyKeyboardStack.append(next) }
            else { modes.kittyKeyboardStack[modes.kittyKeyboardStack.count - 1] = next }
        case 0x3F: // '?' — query: reply with the current flags
            // Skipped: probing programs query this at shell startup, before the tty is in raw
            // mode, so the reply gets echoed back as literal text (see reportPrivateMode above).
            break
        default:
            break
        }
    }

    private func switchAlternate(_ enable: Bool, clearOnEnter: Bool, saveCursor: Bool) {
        if enable {
            guard !onAlternateScreen else { return }
            if saveCursor { primary.saveCursor() }
            onAlternateScreen = true
            current = alternate
            if clearOnEnter { alternate.clearAll() }
        } else {
            guard onAlternateScreen else { return }
            onAlternateScreen = false
            current = primary
            if saveCursor { primary.restoreCursor() }
        }
        // The visible buffer changed wholesale — the next consumer must repaint everything.
        current.markFullyDirty()
    }

    private func deviceStatusReport(_ code: Int) {
        switch code {
        case 5: respond("\u{1b}[0n")                       // "terminal OK"
        case 6: // cursor position report (1-based)
            let snap = current.snapshot()
            respond("\u{1b}[\(snap.cursor.row + 1);\(snap.cursor.col + 1)R")
        default: break
        }
    }

    private func deviceAttributes() {
        // Identify as a VT100 with Advanced Video Option (a safe, widely-accepted reply).
        respond("\u{1b}[?1;2c")
    }

    private func respond(_ s: String) {
        guard !suppressResponses else { return }
        onResponse?(Data(s.utf8))
    }

    private func handleWorkingDirectoryOSC(_ payload: String) {
        // OSC 7 value is a file URL: file://host/path
        if let url = URL(string: payload), url.isFileURL {
            onWorkingDirectoryChange?(url.path)
        } else if payload.hasPrefix("file://") {
            // Fallback: strip scheme + authority manually.
            let withoutScheme = String(payload.dropFirst("file://".count))
            if let slash = withoutScheme.firstIndex(of: "/") {
                onWorkingDirectoryChange?(String(withoutScheme[slash...]))
            }
        }
    }

    private func fullReset() {
        primary.fullReset()
        alternate.fullReset()
        if onAlternateScreen {
            onAlternateScreen = false
            current = primary
        }
        modes = TerminalModes()
        g0 = .ascii
        g1 = .ascii
        glUsesG1 = false
        kittyPending.removeAll()
        kittyTransmittedImages.removeAll()
        kittyPlacementIDsByImageID.removeAll()
        pointerShape = nil
        hyperlinks.removeAll()
        hyperlinkKeys.removeAll()
        nextHyperlinkID = 1
        // A full reset abandons any in-flight command timing — otherwise a 133;D after
        // ESC c reports a spurious command-finished with a pre-reset start time.
        commandStartedAt = nil
        interruptedWithSynchronizedOutput = false
        parser.reset()
    }
}

/// Terminal mode flags that govern how the host encodes keyboard/mouse input. Read by
/// the NSView host's input encoder (Phase 6); set here by DECSET/DECRST.
public struct TerminalModes: Sendable, Equatable {
    public var cursorKeysApplication = false
    public var keypadApplication = false
    public var bracketedPaste = false
    public var focusReporting = false
    /// DECSET 1007 "alternate scroll": wheel events on the alternate screen become arrow
    /// keys. On by default (the iTerm2/Ghostty convention) so less/man/vim scroll out of
    /// the box; programs can opt out with `CSI ? 1007 l`.
    public var alternateScroll = true
    public var mouseClick = false
    public var mouseDrag = false
    public var mouseAny = false
    public var mouseUTF8 = false
    public var mouseSGR = false
    /// DEC private mode 2026 (synchronized output): while set, the program is mid-frame and the
    /// renderer should hold the last presented frame rather than paint partial updates — no
    /// tearing in TUIs (vim, fzf, btop, …). Cleared by the program (or a renderer-side timeout).
    public var synchronizedOutput = false
    /// Kitty keyboard progressive-enhancement flag stack (`CSI > flags u` push / `CSI < u` pop).
    /// Top of stack = active flags; empty = disabled (flags 0). Bits: 1 disambiguate-escape-codes,
    /// 2 report-event-types, 4 report-alternate-keys, 8 report-all-keys-as-escape-codes,
    /// 16 report-associated-text. The input encoder uses CSI-u encoding only when non-zero, so
    /// legacy output is byte-identical until a program opts in.
    public var kittyKeyboardStack: [UInt8] = []
    /// Active Kitty keyboard flags (top of stack, or 0 when none pushed).
    public var kittyKeyboardFlags: UInt8 { kittyKeyboardStack.last ?? 0 }
    /// xterm modifyOtherKeys level (`CSI > 4 ; n m`): 0 off, 1, or 2. Independent of Kitty.
    public var modifyOtherKeys: Int = 0

    public init() {}

    /// Return terminal-private input modes to their normal shell-prompt state. This mirrors the
    /// practical part of a DECSTR-style soft reset without clearing visible screen contents.
    ///
    /// Deliberately leaves `synchronizedOutput` untouched: OSC 133;D (command-finished) can fire
    /// from a sub-command's shell integration while an outer TUI's `?2026h` redraw batch is still
    /// open (e.g. an agentic CLI rendering its status box around a tool's shell output). Forcing
    /// it false here would make the renderer present that batch mid-update — splicing fragments
    /// of two unrelated frames into the same rows. The renderer's own sync timeout already
    /// recovers if a program leaves `?2026h` set forever.
    public mutating func resetForShellPrompt() {
        cursorKeysApplication = false
        keypadApplication = false
        bracketedPaste = false
        focusReporting = false
        alternateScroll = true
        mouseClick = false
        mouseDrag = false
        mouseAny = false
        mouseUTF8 = false
        mouseSGR = false
        kittyKeyboardStack.removeAll()
        modifyOtherKeys = 0
    }

    /// Any mouse-tracking mode is active.
    public var mouseTrackingEnabled: Bool { mouseClick || mouseDrag || mouseAny }
}
