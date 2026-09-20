import Foundation
import CSQLite

public final class Store {
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    public init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard sqlite3_open(root.appendingPathComponent("hookviz.sqlite").path, &db) == SQLITE_OK else { throw HookError("无法打开本地数据库") }
        sqlite3_busy_timeout(db, 3000)
        try execute("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;")
        try execute("CREATE TABLE IF NOT EXISTS state(id INTEGER PRIMARY KEY CHECK(id=1), body BLOB NOT NULL); CREATE TABLE IF NOT EXISTS events(id TEXT PRIMARY KEY, timestamp REAL NOT NULL, body BLOB NOT NULL); CREATE INDEX IF NOT EXISTS event_time ON events(timestamp); CREATE TABLE IF NOT EXISTS executions(id TEXT PRIMARY KEY, timestamp REAL NOT NULL, body BLOB NOT NULL); CREATE INDEX IF NOT EXISTS execution_time ON executions(timestamp); CREATE TABLE IF NOT EXISTS backups(id TEXT PRIMARY KEY, timestamp REAL NOT NULL, body BLOB NOT NULL); CREATE TABLE IF NOT EXISTS journal(id TEXT PRIMARY KEY, timestamp REAL NOT NULL, body BLOB NOT NULL);")
    }
    deinit { sqlite3_close(db) }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }
    private func failure() -> HookError { HookError("SQLite: " + String(cString: sqlite3_errmsg(db))) }
    private func insert<T: Encodable>(_ table: String, id: String, date: Date, value: T) throws {
        let data = try Codec.encode(value)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO \(table)(id,timestamp,body) VALUES(?,?,?)", -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, transient); sqlite3_bind_double(statement, 2, date.timeIntervalSince1970)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32(data.count), transient) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
    }
    private func rows<T: Decodable>(_ sql: String, as type: T.Type) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        var result: [T] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw failure() }
            let bytes = sqlite3_column_blob(statement, 0), count = Int(sqlite3_column_bytes(statement, 0))
            guard let bytes else { throw HookError("数据库记录为空") }
            result.append(try Codec.decode(type, Data(bytes: bytes, count: count)))
        }
        return result
    }
    public func load() throws -> AppState { try rows("SELECT body FROM state WHERE id=1", as: AppState.self).first ?? AppState() }
    public func save(_ state: AppState, finishing journal: String? = nil) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            let data = try Codec.encode(state)
            var s: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO state(id,body) VALUES(1,?)", -1, &s, nil) == SQLITE_OK else { throw failure() }
            defer { sqlite3_finalize(s) }
            _ = data.withUnsafeBytes { sqlite3_bind_blob(s, 1, $0.baseAddress, Int32(data.count), transient) }
            guard sqlite3_step(s) == SQLITE_DONE else { throw failure() }
            if let journal { try deleteJournal(journal) }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }
    public func event(_ value: AuditEvent) throws { try insert("events", id: value.id, date: value.date, value: value) }
    public func execution(_ value: HookExecution) throws { try insert("executions", id: value.id, date: value.date, value: value) }
    public func backup(_ value: Backup) throws { try insert("backups", id: value.id, date: value.date, value: value) }
    public func journal(_ value: WriteJournal) throws { try insert("journal", id: value.id, date: Date(), value: value) }
    public func journals() throws -> [WriteJournal] { try rows("SELECT body FROM journal ORDER BY timestamp", as: WriteJournal.self) }
    public func deleteJournal(_ id: String) throws {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM journal WHERE id=?", -1, &s, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(s) }; sqlite3_bind_text(s, 1, id, -1, transient)
        guard sqlite3_step(s) == SQLITE_DONE else { throw failure() }
    }
    public func events() throws -> [AuditEvent] { try rows("SELECT body FROM events ORDER BY timestamp DESC LIMIT 500", as: AuditEvent.self) }
    public func executions() throws -> [HookExecution] { try rows("SELECT body FROM executions ORDER BY timestamp DESC LIMIT 1000", as: HookExecution.self) }
    public func backups() throws -> [Backup] { try rows("SELECT body FROM backups ORDER BY timestamp DESC", as: Backup.self) }
    public func prune() throws {
        let cutoff = Date().addingTimeInterval(-30 * 86400).timeIntervalSince1970
        try execute("DELETE FROM events WHERE timestamp < \(cutoff); DELETE FROM executions WHERE timestamp < \(cutoff); DELETE FROM backups WHERE timestamp < \(cutoff);")
    }
}
