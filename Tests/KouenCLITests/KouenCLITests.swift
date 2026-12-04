import XCTest
@testable import KouenCLI
import KouenCore
import KouenLSP

/// Coverage for the CLI's pure argument-parsing helpers. `kouen-cli` previously had no test
/// target at all, so a refactor could silently break flag parsing. `flagValue` is the shared
/// extractor behind ~40 subcommands; its "flag present but no value follows" case (returns nil,
/// which callers treat as "not supplied") is the one the audit flagged as untested.
final class KouenCLITests: XCTestCase {
    func testFlagValueReturnsTheFollowingToken() {
        XCTAssertEqual(KouenCLI.flagValue(["--tab", "abc"], flag: "--tab"), "abc")
        XCTAssertEqual(KouenCLI.flagValue(["--cwd", "~", "--tab", "id"], flag: "--tab"), "id")
    }

    func testFlagValueIsNilWhenFlagHasNoValue() {
        // Flag is the final token, so no value follows. Regression guard: this must stay nil (not
        // crash or read past the end), and callers fall back to their usage error.
        XCTAssertNil(KouenCLI.flagValue(["close-tab", "--tab"], flag: "--tab"))
    }

    func testFlagValueIsNilWhenFlagAbsent() {
        XCTAssertNil(KouenCLI.flagValue(["--workspace", "Default"], flag: "--tab"))
        XCTAssertNil(KouenCLI.flagValue([], flag: "--tab"))
    }

    func testFlagValueTakesFirstOccurrence() {
        XCTAssertEqual(KouenCLI.flagValue(["--tab", "first", "--tab", "second"], flag: "--tab"), "first")
    }

    func testFlagValueTakesNextTokenVerbatimEvenIfFlagLike() {
        // Documents current behavior: the token immediately after the flag is taken verbatim, even
        // if it itself looks like a flag — callers validate the value, not flagValue.
        XCTAssertEqual(KouenCLI.flagValue(["--tab", "--oops"], flag: "--tab"), "--oops")
    }

    func testLSPTextLocationParserUsesTrailingLineAndColumn() {
        let base = URL(fileURLWithPath: "/tmp/project")
        let parsed = LSPTextLocationParser.parse("Sources/App.swift:42:10", relativeTo: base)
        XCTAssertEqual(parsed?.fileURL.path, "/tmp/project/Sources/App.swift")
        XCTAssertEqual(parsed?.line, 42)
        XCTAssertEqual(parsed?.column, 10)
        XCTAssertEqual(parsed?.position, LSPPosition(line: 41, character: 9))
    }

    func testLSPTextLocationParserAllowsColonInPath() {
        let parsed = LSPTextLocationParser.parse("/tmp/has:colon/App.swift:3:4")
        XCTAssertEqual(parsed?.fileURL.path, "/tmp/has:colon/App.swift")
        XCTAssertEqual(parsed?.line, 3)
        XCTAssertEqual(parsed?.column, 4)
    }

    func testKouenViewLoadsPlainUTF8() throws {
        let dir = try makeTemporaryDirectory()
        let file = dir.appendingPathComponent("sample.txt")
        try "hello\nworld\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try KouenFilePreviewLoader.load(path: file.path), "hello\nworld\n")
    }

    func testKouenViewRejectsOversizedFiles() throws {
        let dir = try makeTemporaryDirectory()
        let file = dir.appendingPathComponent("large.txt")
        try Data(repeating: 0x61, count: KouenFilePreviewLoader.maxPreviewBytes + 1).write(to: file)
        XCTAssertThrowsError(try KouenFilePreviewLoader.load(path: file.path)) { error in
            XCTAssertEqual(error as? KouenViewError, .tooLarge(KouenFilePreviewLoader.maxPreviewBytes + 1))
        }
    }

    func testKouenViewRejectsBinaryFiles() throws {
        let dir = try makeTemporaryDirectory()
        let file = dir.appendingPathComponent("binary.bin")
        try Data([0xff, 0xfe, 0x00]).write(to: file)
        XCTAssertThrowsError(try KouenFilePreviewLoader.load(path: file.path)) { error in
            XCTAssertEqual(error as? KouenViewError, .binaryOrUnsupportedEncoding)
        }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("KouenCLITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The hand-maintained mirror of the `KouenCLI.main` dispatch `switch`: the canonical verb of
    /// each `case` (the first label, excluding pure aliases like `--version`/`setw`). Whenever a
    /// `case` is added to or removed from the dispatch in `KouenCLI.swift`, update this set; the
    /// bidirectional drift guard below then fails until the catalog matches.
    /// Includes public command groups routed by normalizeWorkspaceArguments before the switch.
    static let dispatchVerbs: Set<String> = [
        "color-check", "theme-preview", "view", "lsp", "remote", "daemon", "version",
        "list-workspaces", "list-surfaces", "list-sessions", "list-agents", "doctor",
        "completions", "project", "workspace", "list-windows", "list-panes", "has-session", "list-commands",
        "get-snapshot", "board", "new-workspace", "new-session", "new-tab", "new-split",
        "select-workspace", "select-tab", "select-session", "close-tab", "close-session",
        "promote-session", "demote-session", "send", "notify", "install", "ping",
        "send-keys", "capture-pane", "pipe-pane", "wait-for", "link-window", "unlink-window",
        "control-mode", "kill-pane", "swap-pane", "resize-pane", "zoom-pane", "copy-mode",
        "rename-tab", "rename-session", "rename-workspace", "detect-agent", "install-hooks",
        "install-shell-integration", "attach", "attach-window", "record", "replay",
        "daemon-stats", "list-clients", "detach-client", "bind-key", "unbind-key", "list-keys",
        "set-buffer", "list-buffers", "show-buffer", "delete-buffer", "paste-buffer",
        "save-buffer", "load-buffer", "select-layout", "next-layout", "previous-layout",
        "rotate-window", "break-pane", "join-pane", "move-pane", "renumber-windows",
        "respawn-pane", "select-pane", "set-option", "show-options", "set-environment",
        "show-environment", "bind-hook", "unbind-hook", "list-hooks", "display-message",
        "kill-server", "start-server", "show-messages",
    ]

    /// Catalog verbs that are *intentionally* not dispatch cases (e.g. a completion-only stub for a
    /// verb handled outside the main switch). Empty today — every catalog verb is also dispatched.
    /// Add a verb here ONLY with a comment justifying why it has no dispatch case.
    static let nonDispatchCatalogVerbs: Set<String> = []

    /// Forward drift guard: `CLICommandCatalog` is the single source of truth for shell completions,
    /// so it must list every top-level verb the dispatch `switch` accepts — otherwise a new
    /// subcommand silently never completes.
    func testCatalogCoversEveryDispatchCommand() {
        let catalog = Set(CLICommandCatalog.canonicalNames)
        let missing = Self.dispatchVerbs.subtracting(catalog).sorted()
        XCTAssertTrue(missing.isEmpty,
                      "CLICommandCatalog is missing dispatch verbs (shell completions will drop them): \(missing)")
    }

    /// Reverse drift guard: every catalog verb must map to a real dispatch case (modulo the explicit
    /// `nonDispatchCatalogVerbs` allowlist). Without this, a future catalog-only verb would ship
    /// phantom completions for a command that does not exist — completing to a hard error.
    func testEveryCatalogCommandIsDispatched() {
        let catalog = Set(CLICommandCatalog.canonicalNames)
        let phantom = catalog.subtracting(Self.dispatchVerbs)
            .subtracting(Self.nonDispatchCatalogVerbs).sorted()
        XCTAssertTrue(phantom.isEmpty,
                      "CLICommandCatalog has verbs with no dispatch case (completions point at nothing): \(phantom). "
                      + "Add a dispatch case in KouenCLI.swift (and to dispatchVerbs), or allowlist it in nonDispatchCatalogVerbs with a reason.")
    }

    // MARK: - bind-hook (`--if` trap)

    func testBindHookRejectsLeadingIfFlagWithoutTrapping() {
        // Regression: ["--if", "cond"] passed the count>=2 guard with ifIndex==0, then
        // `rest[1..<0]` trapped ("Range requires lowerBound <= upperBound", exit 133) before any
        // IPC. Must now parse to nil (caller prints usage + exit 1), not crash.
        XCTAssertNil(KouenCLI.parseBindHook(["--if", "cond"]))
    }

    func testBindHookRejectsIfFlagImmediatelyAfterEvent() {
        // ifIndex==1 means an empty command (event but no source). Reject rather than send a blank
        // command to the daemon.
        XCTAssertNil(KouenCLI.parseBindHook(["ev", "--if", "fmt"]))
    }

    func testBindHookRejectsDanglingIfFlag() {
        // `--if` with no format token following it is malformed.
        XCTAssertNil(KouenCLI.parseBindHook(["ev", "cmd", "--if"]))
    }

    func testBindHookRejectsTooFewTokens() {
        XCTAssertNil(KouenCLI.parseBindHook([]))
        XCTAssertNil(KouenCLI.parseBindHook(["ev"]))
    }

    func testBindHookParsesWellFormedWithCondition() {
        let parsed = KouenCLI.parseBindHook(["ev", "cmd", "--if", "fmt"])
        XCTAssertEqual(parsed?.event, "ev")
        XCTAssertEqual(parsed?.source, "cmd")
        XCTAssertEqual(parsed?.condition, "fmt")
    }

    func testBindHookParsesMultiTokenCommandWithCondition() {
        let parsed = KouenCLI.parseBindHook(["ev", "new-window", "-h", "--if", "fmt"])
        XCTAssertEqual(parsed?.event, "ev")
        XCTAssertEqual(parsed?.source, "new-window -h")
        XCTAssertEqual(parsed?.condition, "fmt")
    }

    func testBindHookParsesWithoutCondition() {
        let parsed = KouenCLI.parseBindHook(["ev", "new-window", "-h"])
        XCTAssertEqual(parsed?.event, "ev")
        XCTAssertEqual(parsed?.source, "new-window -h")
        XCTAssertNil(parsed?.condition)
    }

    // MARK: - parseDetachSequence + resolveDetachSequence

    func testParseDetachSequenceRejectsPlausibleBadInputs() {
        // These all look reasonable to a user but are not in any accepted format; each previously
        // parsed to nil and was silently swallowed, leaving the configured keys ignored.
        XCTAssertNil(KouenCLI.parseDetachSequence("ctrl-d"))
        XCTAssertNil(KouenCLI.parseDetachSequence("^A,d"))
        XCTAssertNil(KouenCLI.parseDetachSequence("300"))   // out of UInt8 range
        XCTAssertNil(KouenCLI.parseDetachSequence(""))
    }

    func testParseDetachSequenceAcceptsValidFormats() {
        XCTAssertEqual(KouenCLI.parseDetachSequence("C-a d"), [0x01, 0x64])
        XCTAssertEqual(KouenCLI.parseDetachSequence("0x01 0x64"), [0x01, 0x64])
        XCTAssertEqual(KouenCLI.parseDetachSequence("1,100"), [1, 100])
    }

    func testResolveDetachSequenceAbsentFlagKeepsDefault() {
        // Flag absent → .absent: the caller keeps its built-in default, never errors.
        XCTAssertEqual(KouenCLI.resolveDetachSequence(["attach", "--surface", "x"]), .absent)
    }

    func testResolveDetachSequenceValidFlagParses() {
        XCTAssertEqual(
            KouenCLI.resolveDetachSequence(["--detach-keys", "C-a d"]),
            .parsed([0x01, 0x64]))
    }

    func testResolveDetachSequenceInvalidFlagFailsLoudly() {
        // Flag provided but unparseable → .invalid with a message naming the bad value and the
        // accepted formats. The attach handlers turn this into exit 64 WITHOUT attaching, so
        // AttachClient.run is never reached.
        guard case .invalid(let message) =
            KouenCLI.resolveDetachSequence(["--detach-keys", "ctrl-d"]) else {
            return XCTFail("expected .invalid")
        }
        XCTAssertTrue(message.contains("ctrl-d"), "message should name the bad value")
        XCTAssertTrue(message.contains("C-a d"), "message should list an accepted format")
    }

    func testResolveDetachSequenceDanglingFlagFailsLoudly() {
        // `--detach-keys` as the LAST token (truncated script arg) has no value. flagValue returns
        // nil, which previously collapsed to .absent and silently kept the default detach keys —
        // not what the user asked for. It must now be .invalid so the user gets a value to detach.
        guard case .invalid(let message) =
            KouenCLI.resolveDetachSequence(["attach", "--surface", "x", "--detach-keys"]) else {
            return XCTFail("expected .invalid for a dangling --detach-keys")
        }
        XCTAssertTrue(message.contains("--detach-keys"), "message should name the flag")
        XCTAssertTrue(message.contains("requires a value"), "message should say a value is required")
    }

    // MARK: - optionalUUIDFlag (new-split --pane / select-layout --main)

    func testOptionalUUIDFlagAbsentIsAbsent() {
        // Absent flag must stay .absent so the daemon applies its default (active pane) — not an error.
        XCTAssertEqual(
            KouenCLI.optionalUUIDFlag(["new-split", "--tab", "t"], flag: "--pane"),
            .absent)
    }

    func testOptionalUUIDFlagValidRoundTrips() {
        let uuid = UUID()
        XCTAssertEqual(
            KouenCLI.optionalUUIDFlag(["--pane", uuid.uuidString], flag: "--pane"),
            .valid(uuid))
    }

    func testOptionalUUIDFlagInvalidFailsWithRawValue() {
        // Bogus UUID → .invalid(raw): the caller errors loudly instead of silently splitting the
        // active pane (the #68 silent-fallback class, missed here for --pane / --main).
        XCTAssertEqual(
            KouenCLI.optionalUUIDFlag(["--pane", "not-a-uuid"], flag: "--pane"),
            .invalid("not-a-uuid"))
    }

    func testOptionalUUIDFlagDanglingIsDistinctFromAbsent() {
        // `--pane` as the LAST token (truncated `new-split --tab X --pane`) has no value. flagValue
        // returns nil, which previously collapsed to .absent and silently split the ACTIVE pane —
        // a wrong-target action. It must now be .dangling so the handler errors loudly.
        XCTAssertEqual(
            KouenCLI.optionalUUIDFlag(["new-split", "--tab", "X", "--pane"], flag: "--pane"),
            .dangling)
    }

    func testFlagIsDanglingDistinguishesAbsentDanglingAndValued() {
        // Present with a following value → not dangling.
        XCTAssertFalse(KouenCLI.flagIsDangling(["--pane", "v"], flag: "--pane"))
        // Present as the last token → dangling.
        XCTAssertTrue(KouenCLI.flagIsDangling(["new-split", "--pane"], flag: "--pane"))
        // Absent entirely → not dangling (it's just absent).
        XCTAssertFalse(KouenCLI.flagIsDangling(["--tab", "t"], flag: "--pane"))
    }

    // MARK: - parseKeyTableArgs (bind-key / unbind-key)

    func testParseKeyTableArgsDefaultsToPrefixWithoutEatingPositionals() {
        // No -T: table defaults to "prefix" and EVERY positional is preserved. Regression: a key
        // spec literally named "prefix" must survive — the implicit default must not strip it.
        let (table, positional) = KouenCLI.parseKeyTableArgs(["bind-key", "prefix", "new-window"])
        XCTAssertEqual(table, "prefix")
        XCTAssertEqual(positional, ["prefix", "new-window"],
                       "the literal 'prefix' key spec must not be removed when -T is absent")
    }

    func testParseKeyTableArgsStripsExplicitTableValue() {
        // With -T <table>, both the flag and its value are removed from the positionals.
        let (table, positional) = KouenCLI.parseKeyTableArgs(["bind-key", "-T", "root", "C-b", "detach-client"])
        XCTAssertEqual(table, "root")
        XCTAssertEqual(positional, ["C-b", "detach-client"])
    }

    func testParseKeyTableArgsExplicitPrefixTableStripsOnlyTheTableToken() {
        // -T prefix AND a key spec also named "prefix": only the table value (first occurrence) is
        // stripped; the key spec "prefix" remains.
        let (table, positional) = KouenCLI.parseKeyTableArgs(["bind-key", "-T", "prefix", "prefix", "new-window"])
        XCTAssertEqual(table, "prefix")
        XCTAssertEqual(positional, ["prefix", "new-window"])
    }

    func testParseKeyTableArgsUnbindKeepsLiteralPrefixSpec() {
        // unbind-key path: removing a key named "prefix" must keep it as the spec, not treat it as
        // the default table.
        let (table, positional) = KouenCLI.parseKeyTableArgs(["unbind-key", "prefix"])
        XCTAssertEqual(table, "prefix")
        XCTAssertEqual(positional, ["prefix"])
    }

    func testParseKeyTableArgsCanonicalizesCopyModeVi() {
        // tmux's `copy-mode-vi` is Kouen's `copy-mode`. Pre-fix, a CLI
        // `bind-key -T copy-mode-vi …` wrote into a phantom table no client
        // consults — the bind silently did nothing.
        let (table, positional) = KouenCLI.parseKeyTableArgs(
            ["bind-key", "-T", "copy-mode-vi", "v", "copy-mode -X begin-selection"])
        XCTAssertEqual(table, "copy-mode")
        XCTAssertEqual(positional, ["v", "copy-mode -X begin-selection"])
        // The emacs table keeps its own name.
        let (emacs, _) = KouenCLI.parseKeyTableArgs(["list-keys", "-T", "copy-mode-emacs"])
        XCTAssertEqual(emacs, "copy-mode-emacs")
    }

    // MARK: - defaultWorkspaceID (new-session fallback)

    func testDefaultWorkspaceIDPrefersActiveOverFirst() {
        let first = Workspace(id: UUID(), name: "First", sessions: [])
        let second = Workspace(id: UUID(), name: "Second", sessions: [])
        let snap = SessionSnapshot(workspaces: [first, second], activeWorkspaceID: second.id)
        XCTAssertEqual(KouenCLI.defaultWorkspaceID(in: snap), second.id)
    }

    func testDefaultWorkspaceIDFallsBackToFirstWhenActiveIsNil() {
        let first = Workspace(id: UUID(), name: "First", sessions: [])
        let snap = SessionSnapshot(workspaces: [first], activeWorkspaceID: nil)
        XCTAssertEqual(KouenCLI.defaultWorkspaceID(in: snap), first.id)
    }

    func testDefaultWorkspaceIDReturnsNilWhenEmpty() {
        let snap = SessionSnapshot(workspaces: [], activeWorkspaceID: nil)
        XCTAssertNil(KouenCLI.defaultWorkspaceID(in: snap))
    }

}

