import Darwin
import Foundation
import os
import SQLite3

/// Atomic per-record payloads and optional lightweight entries. Migration keeps the original
/// JSON array untouched and commits only after every record validates.
final class RecordArchive<Value: Codable & Identifiable>: @unchecked Sendable where Value.ID == UUID {
    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    let legacyURL: URL
    var url: URL { legacyURL.appendingPathExtension("sqlite") }
    private let lock: NSRecursiveLock
    private let project: @Sendable (Data) throws -> Data
    private let projectValue: (@Sendable (Value) throws -> Data)?
    private let descending: Bool
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var db: OpaquePointer?
    private var openedIdentity: FileIdentity?
    private var schemaVerified = false

    convenience init(legacyURL: URL, descending: Bool = false, project: @escaping @Sendable (Data) throws -> Data = { $0 }) {
        self.init(legacyURL: legacyURL, descending: descending, project: project, projectValue: nil)
    }

    init(
        legacyURL: URL,
        descending: Bool = false,
        project: @escaping @Sendable (Data) throws -> Data,
        projectValue: (@Sendable (Value) throws -> Data)?
    ) {
        self.legacyURL = legacyURL
        self.descending = descending
        self.project = project
        self.projectValue = projectValue
        lock = RecordArchiveFileLock.lock(for: legacyURL)
    }

    deinit {
        closeLocked()
    }

    func checkpoint() throws {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        let status = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        guard status == SQLITE_OK else { throw failure(db) }
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        closeLocked()
    }

    func replaceAll(_ values: [Value]) throws {
        try database(forWriting: true) { db in
            try transaction(db) {
                try execute(db, "DELETE FROM records")
                for value in values {
                    let payload = try encoder.encode(value)
                    let summary = try projectValue?(value) ?? project(payload)
                    try write(db, id: value.id, payload: payload, summary: summary, replacing: false)
                }
            }
        }
    }

    func load() throws -> [Value] {
        try database(forWriting: false) { db in
            let statement = try prepare(db, "SELECT summary FROM records ORDER BY rowid " + (descending ? "DESC" : "ASC"))
            defer { sqlite3_finalize(statement) }
            var values: [Value] = []
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { return values }
                guard status == SQLITE_ROW else { throw failure(db) }
                values.append(try decoder.decode(Value.self, from: data(statement, column: 0)))
            }
        }
    }

    func record(id: UUID) throws -> Value? {
        try database(forWriting: false) { try read($0, id: id) }
    }

    func upsert(_ value: Value, summaryData: Data? = nil) throws {
        try database(forWriting: true) { db in
            try transaction(db) {
                let payload = try encoder.encode(value)
                let summary = try summaryData ?? projectValue?(value) ?? project(payload)
                try write(db, id: value.id, payload: payload, summary: summary)
            }
        }
    }

    func update(id: UUID, transform: (Value) throws -> Value?) throws -> Bool {
        try database(forWriting: true) { db in
            try transaction(db) {
                guard let original = try read(db, id: id) else { return false }
                if let updated = try transform(original) {
                    guard updated.id == id else { throw WorkflowEvidenceError.invalid("Record identity cannot change.") }
                    let payload = try encoder.encode(updated)
                    let summary = try projectValue?(updated) ?? project(payload)
                    try write(db, id: id, payload: payload, summary: summary)
                } else {
                    let statement = try prepare(db, "DELETE FROM records WHERE id = ?")
                    defer { sqlite3_finalize(statement) }
                    bind(id.uuidString, to: statement, column: 1)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
                }
                return true
            }
        }
    }

    private func read(_ db: OpaquePointer, id: UUID) throws -> Value? {
        let statement = try prepare(db, "SELECT payload FROM records WHERE id = ?")
        defer { sqlite3_finalize(statement) }
        bind(id.uuidString, to: statement, column: 1)
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw failure(db) }
        return try decoder.decode(Value.self, from: data(statement, column: 0))
    }

    private func write(_ db: OpaquePointer, id: UUID, payload: Data, summary: Data, replacing: Bool = true) throws {
        let sql = replacing ? "INSERT INTO records(id,payload,summary) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload,summary=excluded.summary"
                            : "INSERT INTO records(id,payload,summary) VALUES(?,?,?)"
        let statement = try prepare(db, sql)
        defer { sqlite3_finalize(statement) }
        bind(id.uuidString, to: statement, column: 1)
        bind(payload, to: statement, column: 2); bind(summary, to: statement, column: 3)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
    }

    /// Preserve metrics, cohort identity, ownership and reviews without retaining
    /// answer bodies or submitted graphs. Output views hydrate before rendering.
    private func database<T>(forWriting: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        try refuseLinks()
        if forWriting && FileManager.default.fileExists(atPath: url.path) && Darwin.access(url.path, W_OK) != 0 {
            throw WorkflowEvidenceError.invalid("Saved history is read-only.")
        }
        let db = try openIfNeeded(forWriting: forWriting)
        if !schemaVerified {
            do {
                if try schemaVersion(db) == 1 {
                    schemaVerified = true
                } else {
                    try transaction(db) {
                        try execute(db, "CREATE TABLE IF NOT EXISTS metadata(version INTEGER NOT NULL)")
                        let version = try prepare(db, "SELECT version FROM metadata")
                        let status = sqlite3_step(version)
                        let migrated = status == SQLITE_ROW
                        let supported = !migrated || sqlite3_column_int(version, 0) == 1
                        sqlite3_finalize(version)
                        guard (status == SQLITE_ROW || status == SQLITE_DONE), supported else { throw failure(db) }
                        if !migrated {
                            try execute(db, "CREATE TABLE records(id TEXT PRIMARY KEY NOT NULL,payload BLOB NOT NULL,summary BLOB NOT NULL)")
                            try JSONRecordStream.forEach(at: legacyURL) { payload in
                                let value = try decoder.decode(Value.self, from: payload)
                                let summary = try projectValue?(value) ?? project(payload)
                                try write(db, id: value.id, payload: payload, summary: summary, replacing: false)
                            }
                            try execute(db, "INSERT INTO metadata VALUES(1)")
                        }
                    }
                    schemaVerified = true
                }
            } catch {
                closeLocked()
                throw error
            }
        }
        return try body(db)
    }

    private func openIfNeeded(forWriting: Bool) throws -> OpaquePointer {
        if let db {
            if let current = currentIdentity(at: url.path), current == openedIdentity {
                return db
            }
            closeLocked()
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let opened = handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw WorkflowEvidenceError.invalid("Saved history could not be opened.")
        }
        do {
            sqlite3_busy_timeout(opened, 5000)
            try execute(opened, "PRAGMA busy_timeout=5000")
            if try journalMode(opened) != "wal", forWriting || Darwin.access(url.path, W_OK) == 0 {
                try execute(opened, "PRAGMA journal_mode=WAL")
            }
            try execute(opened, "PRAGMA synchronous=NORMAL")
            self.db = opened
            self.openedIdentity = currentIdentity(at: url.path)
            self.schemaVerified = false
            return opened
        } catch {
            sqlite3_close_v2(opened)
            throw error
        }
    }

    private func closeLocked() {
        guard let db else { return }
        _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
        sqlite3_close_v2(db)
        self.db = nil
        self.openedIdentity = nil
        self.schemaVerified = false
    }

    private func refuseLinks() throws {
        for path in [legacyURL.path, url.path, url.path + "-wal", url.path + "-shm"] {
            var st = stat()
            if Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                throw WorkflowEvidenceError.invalid("Saved history cannot be a symbolic link.")
            }
        }
    }

    private func currentIdentity(at path: String) -> FileIdentity? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return nil }
        return FileIdentity(device: st.st_dev, inode: st.st_ino)
    }

    private func journalMode(_ db: OpaquePointer) throws -> String {
        let statement = try prepare(db, "PRAGMA journal_mode")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
            throw failure(db)
        }
        return String(cString: text).lowercased()
    }

    private func schemaVersion(_ db: OpaquePointer) throws -> Int32? {
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(db, "SELECT version FROM metadata", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        if status != SQLITE_OK {
            // Only a new database lacks the metadata table; other failures are
            // corruption or I/O errors and must never authorize migration.
            let check = try prepare(db, "SELECT name FROM sqlite_master WHERE name='metadata'")
            defer { sqlite3_finalize(check) }
            guard sqlite3_step(check) == SQLITE_DONE else { throw failure(db) }
            return nil
        }
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW, sqlite3_column_int(statement, 0) == 1 else {
            throw WorkflowEvidenceError.invalid("Unsupported history schema.")
        }
        return 1
    }

    private func transaction<T>(_ db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try execute(db, "BEGIN IMMEDIATE")
        do { let value = try body(); try execute(db, "COMMIT"); return value }
        catch { try? execute(db, "ROLLBACK"); throw error }
    }
    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure(db) }
    }
    private func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure(db) }
        return statement
    }
    private func failure(_ db: OpaquePointer) -> Error {
        WorkflowEvidenceError.invalid("Saved history: \(String(cString: sqlite3_errmsg(db)))")
    }
    private func bind(_ value: String, to statement: OpaquePointer, column: Int32) {
        _ = value.withCString { sqlite3_bind_text(statement, column, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    }
    private func bind(_ value: Data, to statement: OpaquePointer, column: Int32) {
        _ = value.withUnsafeBytes { sqlite3_bind_blob(statement, column, $0.baseAddress, Int32(value.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    }
    private func data(_ statement: OpaquePointer, column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
}

private enum RecordArchiveFileLock {
    private static let registry = OSAllocatedUnfairLock(initialState: [String: NSRecursiveLock]())
    static func lock(for url: URL) -> NSRecursiveLock {
        registry.withLock { locks in
            let key = url.standardizedFileURL.path
            if let lock = locks[key] { return lock }
            let lock = NSRecursiveLock()
            locks[key] = lock
            return lock
        }
    }
}
