import Foundation
import SQLite3

/// Reads Orca's own conversation state (the Electron ADE's
/// `agent-session-domain.db`) to tell whether the conversation behind a
/// Claude session is still executing.
///
/// Orca drives Claude Code over stream-json and keeps one conversation's state
/// in that database. A coordinator conversation's own Claude turn ends — a
/// `Stop` hook fires — as soon as it has dispatched work with
/// `orca orchestration worker-start`: the work goes on in a worker
/// conversation, a separate Claude session with its own card and its own
/// hooks. Orca's UI keeps the conversation running until the worker settles,
/// while CodeIsland only sees the coordinator's `Stop` and would show its card
/// as done. Orca's journal knows the difference: a conversation has a live
/// turn (`journal_chat_state.derived_turn_item_id`), and its `agent-start`
/// rows name the workers it dispatched.
public enum OrcaOrchestration {
    /// Bundle id Orca stamps on the Claude processes it spawns.
    public static let bundleIdentifier = "com.stablyai.orca"

    /// Hook-event field the app adds to a coordinator's `Stop` while its Orca
    /// conversation still has running workers. The reducer reads it like any
    /// other background-work wait, so the card stays running and no completion
    /// is announced.
    public static let waitingOnWorkersKey = "_orca_orchestration_waiting"

    /// Orca's agent-session database for a home directory.
    public static func databasePath(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        homeDirectory + "/Library/Application Support/orca/agent-session-domain.db"
    }

    /// Whether the Orca conversation behind one Claude session still runs.
    /// nil when Orca's database cannot be read (not installed, older schema),
    /// so callers can tell "no" from "don't know".
    public static func isActive(
        claudeSessionId: String,
        databasePath: String = databasePath()
    ) -> Bool? {
        guard let active = activeClaudeSessions(
            databasePath: databasePath,
            claudeSessionIds: [claudeSessionId]
        ) else { return nil }
        return active.contains(claudeSessionId)
    }

    /// The Claude sessions among `claudeSessionIds` whose Orca conversation
    /// is still executing: one of the conversation's own turns is live, or a
    /// worker it dispatched, directly or through further workers, is running.
    ///
    /// Returns nil when the database is missing or cannot be read (an older
    /// Orca without these tables included); an empty set means Orca says none
    /// of the given sessions is active.
    public static func activeClaudeSessions(
        databasePath: String = databasePath(),
        claudeSessionIds: Set<String>
    ) -> Set<String>? {
        guard !claudeSessionIds.isEmpty else { return [] }
        guard let db = openReadOnly(databasePath) else { return nil }
        defer { sqlite3_close_v2(db) }
        sqlite3_busy_timeout(db, 150)

        // Conversations and the provider sessions they have run.
        guard let recordRows = query(db, sql: "SELECT record_json FROM agent_session_records;") else {
            return nil
        }
        var conversationsByClaudeSession: [String: Set<String>] = [:]
        var runningConversations: Set<String> = []
        for row in recordRows {
            guard let raw = row.first ?? nil,
                  let data = raw.data(using: .utf8),
                  let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let orcaSessionId = record["sessionId"] as? String,
                  !orcaSessionId.isEmpty else { continue }
            if let lastTurn = record["lastTurn"] as? [String: Any],
               (lastTurn["state"] as? String)?.lowercased() == "open" {
                runningConversations.insert(orcaSessionId)
            }
            guard let chain = record["providerHandleChain"] as? [[String: Any]] else { continue }
            for link in chain {
                guard let handle = link["handle"] as? [String: Any],
                      let providerSessionId = handle["sessionId"] as? String,
                      !providerSessionId.isEmpty else { continue }
                conversationsByClaudeSession[providerSessionId, default: []].insert(orcaSessionId)
            }
        }

        // Conversations whose own turn is live right now.
        if let stateRows = query(db, sql: "SELECT session_id, derived_turn_item_id FROM journal_chat_state;") {
            for row in stateRows {
                guard let sessionId = row.first ?? nil,
                      let derived = row.count > 1 ? row[1] : nil,
                      !derived.isEmpty else { continue }
                runningConversations.insert(sessionId)
            }
        }

        // Worker edges: a conversation's `agent-start` rows name the worker
        // conversation it dispatched (body.worker.party.orcaSessionId).
        var parentsByWorker: [String: Set<String>] = [:]
        if let startRows = query(
            db,
            sql: "SELECT session_id, payload_json FROM journal_items WHERE kind = 'agent-start';"
        ) {
            for row in startRows {
                guard let parent = row.first ?? nil,
                      let payload = row.count > 1 ? row[1] : nil,
                      let data = payload.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let body = json["body"] as? [String: Any],
                      let worker = body["worker"] as? [String: Any],
                      let party = worker["party"] as? [String: Any],
                      let workerSessionId = party["orcaSessionId"] as? String,
                      !workerSessionId.isEmpty else { continue }
                parentsByWorker[workerSessionId, default: []].insert(parent)
            }
        }

        // A running worker keeps every coordinator conversation above it running.
        var active = runningConversations
        var queue = Array(runningConversations)
        while let current = queue.popLast() {
            for parent in parentsByWorker[current] ?? [] where active.insert(parent).inserted {
                queue.append(parent)
            }
        }

        var result: Set<String> = []
        for claudeSessionId in claudeSessionIds {
            guard let conversations = conversationsByClaudeSession[claudeSessionId] else { continue }
            if conversations.contains(where: { active.contains($0) }) {
                result.insert(claudeSessionId)
            }
        }
        return result
    }

    // MARK: - SQLite (read-only)

    /// Rows of text columns; nil when the query cannot run (missing table,
    /// locked database, …). A NULL column is an empty string.
    private static func query(_ db: OpaquePointer, sql: String) -> [[String?]]? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[String?]] = []
        let columnCount = sqlite3_column_count(statement)
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [String?] = []
            row.reserveCapacity(Int(columnCount))
            for column in 0..<columnCount {
                if let text = sqlite3_column_text(statement, column) {
                    row.append(String(cString: text))
                } else {
                    row.append(nil)
                }
            }
            rows.append(row)
        }
        return rows
    }

    /// A read-only connection. A WAL database whose -wal/-shm files are gone
    /// (Orca closed cleanly) cannot be opened read-only: fall back to an
    /// immutable URI, which reads the file without creating or locking any.
    private static func openReadOnly(_ path: String) -> OpaquePointer? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        guard let db = sqlite3Open(path, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX) else {
            return nil
        }
        if sqlite3_exec(db, "SELECT 1 FROM sqlite_master LIMIT 1;", nil, nil, nil) == SQLITE_CANTOPEN {
            sqlite3_close_v2(db)
            var components = URLComponents()
            components.scheme = "file"
            components.path = path
            components.queryItems = [URLQueryItem(name: "immutable", value: "1")]
            guard let uri = components.string else { return nil }
            return sqlite3Open(uri, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI)
        }
        return db
    }

    private static func sqlite3Open(_ filename: String, flags: Int32) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(filename, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            return nil
        }
        return db
    }
}
