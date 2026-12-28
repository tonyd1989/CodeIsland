import XCTest
import SQLite3
@testable import CodeIslandCore

/// Orca's coordinator conversation stops its own Claude turn after dispatching
/// a worker; Orca keeps the conversation running while the worker runs. The
/// database read and the Stop/SessionStart reducer rules must agree.
final class OrcaOrchestrationTests: XCTestCase {

    // MARK: - OrcaOrchestration database read

    func testCoordinatorIsActiveWhileDispatchedWorkerTurnRuns() throws {
        let db = try makeDatabase()
        defer { try? FileManager.default.removeItem(atPath: db) }
        try insertRecord(db, orcaSession: "orca-coord", claudeSessions: ["claude-coord"], lastTurn: "settled")
        try insertRecord(db, orcaSession: "orca-worker", claudeSessions: ["claude-worker"], lastTurn: "open")
        try insertRunningTurn(db, orcaSession: "orca-worker", derived: "turn-1")
        try insertAgentStart(db, coordinator: "orca-coord", worker: "orca-worker")

        let active = OrcaOrchestration.activeClaudeSessions(
            databasePath: db,
            claudeSessionIds: ["claude-coord", "claude-worker", "claude-unrelated"]
        )
        XCTAssertEqual(active, ["claude-coord", "claude-worker"])
    }

    func testCoordinatorIsInactiveOnceTheWorkerTurnSettles() throws {
        let db = try makeDatabase()
        defer { try? FileManager.default.removeItem(atPath: db) }
        try insertRecord(db, orcaSession: "orca-coord", claudeSessions: ["claude-coord"], lastTurn: "settled")
        try insertRecord(db, orcaSession: "orca-worker", claudeSessions: ["claude-worker"], lastTurn: "settled")
        try insertRunningTurn(db, orcaSession: "orca-worker", derived: "")
        try insertAgentStart(db, coordinator: "orca-coord", worker: "orca-worker")

        let active = OrcaOrchestration.activeClaudeSessions(
            databasePath: db,
            claudeSessionIds: ["claude-coord", "claude-worker"]
        )
        XCTAssertEqual(active, [])
    }

    func testNestedWorkerKeepsEveryCoordinatorAboveItActive() throws {
        let db = try makeDatabase()
        defer { try? FileManager.default.removeItem(atPath: db) }
        try insertRecord(db, orcaSession: "orca-top", claudeSessions: ["claude-top"], lastTurn: "settled")
        try insertRecord(db, orcaSession: "orca-mid", claudeSessions: ["claude-mid"], lastTurn: "settled")
        try insertRecord(db, orcaSession: "orca-leaf", claudeSessions: ["claude-leaf"], lastTurn: "open")
        try insertRunningTurn(db, orcaSession: "orca-leaf", derived: "turn-2")
        try insertAgentStart(db, coordinator: "orca-top", worker: "orca-mid")
        try insertAgentStart(db, coordinator: "orca-mid", worker: "orca-leaf")

        let active = OrcaOrchestration.activeClaudeSessions(
            databasePath: db,
            claudeSessionIds: ["claude-top", "claude-mid", "claude-leaf"]
        )
        XCTAssertEqual(active, ["claude-top", "claude-mid", "claude-leaf"])
    }

    func testConversationWithItsOwnLiveTurnIsActive() throws {
        let db = try makeDatabase()
        defer { try? FileManager.default.removeItem(atPath: db) }
        try insertRecord(db, orcaSession: "orca-a", claudeSessions: ["claude-a"], lastTurn: "settled")
        try insertRunningTurn(db, orcaSession: "orca-a", derived: "turn-a")

        let active = OrcaOrchestration.activeClaudeSessions(
            databasePath: db,
            claudeSessionIds: ["claude-a"]
        )
        XCTAssertEqual(active, ["claude-a"])
    }

    func testMissingOrForeignDatabaseIsUnknown() throws {
        XCTAssertNil(OrcaOrchestration.activeClaudeSessions(
            databasePath: "/nonexistent/orca-\(UUID().uuidString).db",
            claudeSessionIds: ["claude-coord"]
        ))
        let empty = NSTemporaryDirectory() + "orca-empty-\(UUID().uuidString).db"
        XCTAssertEqual(sqlite3_open(empty, &opaqueDb), SQLITE_OK)
        sqlite3_close(opaqueDb)
        defer { try? FileManager.default.removeItem(atPath: empty) }
        XCTAssertNil(OrcaOrchestration.activeClaudeSessions(
            databasePath: empty,
            claudeSessionIds: ["claude-coord"]
        ))
    }

    // MARK: - Reducer

    func testStopWaitingOnOrcaWorkersKeepsCardRunningWithoutCompletion() throws {
        var sessions: [String: SessionSnapshot] = [:]
        let sessionId = "cef17fcb-test"
        reduceAndIgnore(&sessions, [
            "hook_event_name": "SessionStart",
            "session_id": sessionId,
            "cwd": "/Users/me/orca/workspaces/demo/w1",
            "source": "startup",
        ])
        reduceAndIgnore(&sessions, [
            "hook_event_name": "UserPromptSubmit",
            "session_id": sessionId,
            "prompt": "task",
        ])
        let stop = try XCTUnwrap(HookEvent(json: [
            "hook_event_name": "Stop",
            "session_id": sessionId,
            "last_assistant_message": "dispatched a worker",
            OrcaOrchestration.waitingOnWorkersKey: true,
        ]))
        let reduction = reduceHookEvent(sessions: &sessions, event: stop, maxHistory: 20)

        XCTAssertEqual(sessions[sessionId]?.status, .running)
        XCTAssertEqual(sessions[sessionId]?.currentTool, AntigravityHookContract.backgroundTaskLabel)
        XCTAssertFalse(reduction.facts.endedTurn)
        XCTAssertTrue(reduction.facts.waitingOnBackgroundWork)
    }

    func testPlainStopStillSettlesIdle() throws {
        var sessions: [String: SessionSnapshot] = [:]
        let sessionId = "plain-test"
        reduceAndIgnore(&sessions, ["hook_event_name": "UserPromptSubmit", "session_id": sessionId, "prompt": "hi"])
        let stop = try XCTUnwrap(HookEvent(json: [
            "hook_event_name": "Stop",
            "session_id": sessionId,
            "last_assistant_message": "done",
        ]))
        let reduction = reduceHookEvent(sessions: &sessions, event: stop, maxHistory: 20)
        XCTAssertEqual(sessions[sessionId]?.status, .idle)
        XCTAssertTrue(reduction.facts.endedTurn)
    }

    func testSessionStartMidTurnKeepsCardRunning() throws {
        var sessions: [String: SessionSnapshot] = [:]
        let sessionId = "mid-turn-restart"
        reduceAndIgnore(&sessions, ["hook_event_name": "UserPromptSubmit", "session_id": sessionId, "prompt": "task"])
        reduceAndIgnore(&sessions, [
            "hook_event_name": "PreToolUse",
            "session_id": sessionId,
            "tool_name": "Bash",
            "tool_use_id": "tu-1",
            "tool_input": ["command": "ls"],
        ])
        XCTAssertEqual(sessions[sessionId]?.status, .running)

        reduceAndIgnore(&sessions, [
            "hook_event_name": "SessionStart",
            "session_id": sessionId,
            "cwd": "/Users/me/orca/workspaces/demo/w1",
            "source": "resume",
        ])

        XCTAssertEqual(sessions[sessionId]?.status, .running)
        XCTAssertEqual(sessions[sessionId]?.currentTool, "Bash")
    }

    func testSessionStartAfterIdleStartsIdle() throws {
        var sessions: [String: SessionSnapshot] = [:]
        let sessionId = "idle-restart"
        reduceAndIgnore(&sessions, ["hook_event_name": "UserPromptSubmit", "session_id": sessionId, "prompt": "task"])
        reduceAndIgnore(&sessions, ["hook_event_name": "Stop", "session_id": sessionId, "last_assistant_message": "done"])
        XCTAssertEqual(sessions[sessionId]?.status, .idle)

        reduceAndIgnore(&sessions, ["hook_event_name": "SessionStart", "session_id": sessionId, "source": "startup"])
        XCTAssertEqual(sessions[sessionId]?.status, .idle)
        XCTAssertNil(sessions[sessionId]?.currentTool)
    }

    // MARK: - Helpers

    private var opaqueDb: OpaquePointer?

    private func reduceAndIgnore(_ sessions: inout [String: SessionSnapshot], _ json: [String: Any]) {
        guard let event = HookEvent(json: json) else {
            XCTFail("bad hook event")
            return
        }
        _ = reduceHookEvent(sessions: &sessions, event: event, maxHistory: 20)
    }

    private func makeDatabase() throws -> String {
        let path = NSTemporaryDirectory() + "orca-test-\(UUID().uuidString).db"
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertNotNil(db)
        for sql in [
            "CREATE TABLE agent_session_records (record_json TEXT NOT NULL);",
            "CREATE TABLE journal_chat_state (session_id TEXT PRIMARY KEY, derived_turn_item_id TEXT);",
            "CREATE TABLE journal_items (session_id TEXT NOT NULL, kind TEXT NOT NULL, payload_json TEXT NOT NULL);",
        ] {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        sqlite3_close(db)
        return path
    }

    private func insertRecord(_ path: String, orcaSession: String, claudeSessions: [String], lastTurn: String) throws {
        let chain: [[String: Any]] = claudeSessions.map {
            ["handle": ["provider": "claude", "sessionId": $0]]
        }
        let record: [String: Any] = [
            "sessionId": orcaSession,
            "provider": "claude",
            "providerHandleChain": chain,
            "lastTurn": ["state": lastTurn],
        ]
        let text = String(data: try JSONSerialization.data(withJSONObject: record), encoding: .utf8)!
        try exec(path, "INSERT INTO agent_session_records(record_json) VALUES (\(sqlString(text)));")
    }

    private func insertRunningTurn(_ path: String, orcaSession: String, derived: String) throws {
        try exec(
            path,
            "INSERT OR REPLACE INTO journal_chat_state(session_id, derived_turn_item_id) VALUES (\(sqlString(orcaSession)), \(sqlString(derived)));"
        )
    }

    private func insertAgentStart(_ path: String, coordinator: String, worker: String) throws {
        let payload: [String: Any] = [
            "body": ["worker": ["party": ["orcaSessionId": worker]]],
        ]
        let text = String(data: try JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!
        try exec(
            path,
            "INSERT INTO journal_items(session_id, kind, payload_json) VALUES (\(sqlString(coordinator)), 'agent-start', \(sqlString(text)));"
        )
    }

    private func exec(_ path: String, _ sql: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
    }

    private func sqlString(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }
}
