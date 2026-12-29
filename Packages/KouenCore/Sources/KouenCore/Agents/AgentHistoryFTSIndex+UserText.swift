import Foundation
#if canImport(SQLite3)
import SQLite3

/// `session_user_fts`: one row per session holding only the title and what the person typed.
/// Kept apart from `session_fts`, whose rows are 256 KB transcript chunks, so a question asked
/// once in a very long session still scores as a question and not as a drop in the transcript.
extension AgentHistoryFTSIndex {
    static let userTextTable = "session_user_fts"
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static let createUserTextSQL = """
    CREATE VIRTUAL TABLE IF NOT EXISTS session_user_fts USING fts5(
        session_id UNINDEXED, title, user_text, prompt_count UNINDEXED, tokenize = 'unicode61'
    );
    """

    /// Replaces the session's row, or extends it when only new transcript lines were read.
    /// Caller holds `lock` and has an open transaction.
    func writeUserTextLocked(sessionID: String, title: String, prompts: [String], promptCount: Int?, append: Bool) throws {
        var text = prompts.joined(separator: "\n")
        var count = promptCount
        if append, let old = userTextLocked(sessionID: sessionID) {
            text = [old.text, text].filter { !$0.isEmpty }.joined(separator: "\n")
            count = promptCount.map { $0 + (old.count ?? 0) }
        }
        try run("DELETE FROM session_user_fts WHERE session_id = ?1;") { sqlite3_bind_text($0, 1, sessionID, -1, Self.transient) }
        try run("INSERT INTO session_user_fts(session_id, title, user_text, prompt_count) VALUES (?1, ?2, ?3, ?4);") {
            sqlite3_bind_text($0, 1, sessionID, -1, Self.transient)
            sqlite3_bind_text($0, 2, title, -1, Self.transient)
            sqlite3_bind_text($0, 3, text, -1, Self.transient)
            if let count { sqlite3_bind_int64($0, 4, Int64(count)) } else { sqlite3_bind_null($0, 4) }
        }
    }

    private func run(_ sql: String, bind: (OpaquePointer) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }

    private func userTextLocked(sessionID: String) -> (text: String, count: Int?)? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT user_text, prompt_count FROM session_user_fts WHERE session_id = ?1;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionID, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let count = sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 1))
        return (sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "", count)
    }

    /// What the person typed in each of these sessions, one prompt per line.
    func userTexts(ids: [String]) -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        lock.lock()
        defer { lock.unlock() }
        guard db != nil else { return [:] }
        var texts: [String: String] = [:]
        let slots = ids.indices.map { "?\($0 + 1)" }.joined(separator: ",")
        query("SELECT session_id, user_text FROM session_user_fts WHERE session_id IN (\(slots));", ids) { stmt, id in
            texts[id] = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
        }
        return texts
    }

    /// Every session matching at least one word, with its match strength by speaker.
    /// `substring` is for scripts the tokenizer cannot split into words, such as Thai.
    func signals(words: [String], substring: Bool) -> [String: AgentHistorySignal] {
        guard !words.isEmpty else { return [:] }
        lock.lock()
        defer { lock.unlock() }
        guard db != nil else { return [:] }
        return substring ? substringSignalsLocked(words) : wordSignalsLocked(words)
    }

    private func wordSignalsLocked(_ words: [String]) -> [String: AgentHistorySignal] {
        let terms = words.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*" }
        var signals: [String: AgentHistorySignal] = [:]
        // Tool names weigh nothing: a session that called `ha_get_history` is not about history.
        // It stays findable, at the end of the list.
        query("SELECT session_id, bm25(session_fts, 0, 3, 1, 1, 2.5, 1.5, 1.5, 1, 0) FROM session_fts WHERE session_fts MATCH ?1;",
              [terms.joined(separator: " OR ")]) { stmt, id in
            signals[id, default: .init()].mentioned = max(signals[id]?.mentioned ?? 0, -sqlite3_column_double(stmt, 1))
        }
        query("SELECT session_id, bm25(session_user_fts, 0, 2, 1, 0) FROM session_user_fts WHERE session_user_fts MATCH ?1;",
              [terms.joined(separator: " OR ")]) { stmt, id in
            signals[id, default: .init()].asked = -sqlite3_column_double(stmt, 1)
        }
        var asked: Set<String>?, any: Set<String>?
        for term in terms {
            var askedIDs = Set<String>()
            query("SELECT session_id FROM session_user_fts WHERE session_user_fts MATCH ?1;", [term]) { _, id in askedIDs.insert(id) }
            var anyIDs = askedIDs
            query("SELECT DISTINCT session_id FROM session_fts WHERE session_fts MATCH ?1;", [term]) { _, id in anyIDs.insert(id) }
            asked = asked?.intersection(askedIDs) ?? askedIDs
            any = any?.intersection(anyIDs) ?? anyIDs
        }
        for id in asked ?? [] { signals[id]?.askedAllWords = true }
        for id in any ?? [] { signals[id]?.hasAllWords = true }
        addPromptCountsLocked(&signals)
        return signals
    }

    private func substringSignalsLocked(_ words: [String]) -> [String: AgentHistorySignal] {
        var asked: [String: [Int]] = [:], mentioned: [String: [Bool]] = [:]
        let counts = words.indices.map { i in
            "(length(t) - length(replace(t, lower(?\(i + 1)), ''))) / length(?\(i + 1))"
        }.joined(separator: ", ")
        query("SELECT session_id, \(counts) FROM (SELECT session_id, lower(title || char(10) || user_text) AS t FROM session_user_fts);", words) { stmt, id in
            asked[id] = words.indices.map { Int(sqlite3_column_int64(stmt, Int32($0 + 1))) }
        }
        let found = words.indices.map { "max(instr(t, lower(?\($0 + 1))) > 0)" }.joined(separator: ", ")
        query("""
        SELECT session_id, \(found) FROM (
            SELECT session_id, lower(full_transcript || char(10) || title || char(10) || first_prompt || char(10) || git_branch || char(10) || repo_name || char(10) || files_edited) AS t FROM session_fts
        ) GROUP BY session_id;
        """, words) { stmt, id in
            mentioned[id] = words.indices.map { sqlite3_column_int(stmt, Int32($0 + 1)) != 0 }
        }
        let total = Double(max(asked.count, 1))
        let rarity = words.indices.map { i in
            log(1 + total / Double(1 + asked.values.reduce(0) { $0 + ($1[i] > 0 ? 1 : 0) }))
        }
        var signals: [String: AgentHistorySignal] = [:]
        for id in Set(asked.keys).union(mentioned.keys) {
            let a = asked[id] ?? words.map { _ in 0 }, m = mentioned[id] ?? words.map { _ in false }
            guard words.indices.allSatisfy({ a[$0] > 0 || m[$0] }) else { continue }
            // Repeats count, but with a ceiling: the third mention already says it is the topic.
            signals[id] = AgentHistorySignal(
                asked: words.indices.reduce(0) { $0 + rarity[$1] * Double(min(3, a[$1])).squareRoot() },
                mentioned: words.indices.reduce(0) { $0 + (m[$1] ? rarity[$1] : 0) },
                askedAllWords: a.allSatisfy { $0 > 0 }, hasAllWords: true
            )
        }
        addPromptCountsLocked(&signals)
        return signals
    }

    private func addPromptCountsLocked(_ signals: inout [String: AgentHistorySignal]) {
        query("SELECT session_id, prompt_count FROM session_user_fts WHERE prompt_count IS NOT NULL;", []) { stmt, id in
            signals[id]?.promptCount = Int(sqlite3_column_int64(stmt, 1))
        }
    }

    private func query(_ sql: String, _ values: [String], _ row: (OpaquePointer, String) -> Void) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in values.enumerated() { sqlite3_bind_text(stmt, Int32(index + 1), value, -1, Self.transient) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = sqlite3_column_text(stmt, 0) else { continue }
            row(stmt, String(cString: id))
        }
    }
}
#else
extension AgentHistoryFTSIndex {
    func signals(words: [String], substring: Bool) -> [String: AgentHistorySignal] { [:] }
    func userTexts(ids: [String]) -> [String: String] { [:] }
}
#endif
