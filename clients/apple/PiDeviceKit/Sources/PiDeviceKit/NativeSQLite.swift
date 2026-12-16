import Foundation
import SQLite3

/// One system SQLite connection for pi-durable's portable SQLite core, used only on the JS queue. Statements are
/// cached by SQL text, as chord's Node adapter does, and values convert like `node:sqlite`'s defaults.
final class NativeSQLite {
    struct Failure: Error {
        let message: String
    }

    private static let statementCacheLimit = 256
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private var database: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private var statementOrder: [String] = []

    init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &database, flags, nil) == SQLITE_OK else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            sqlite3_close_v2(database)
            database = nil
            throw Failure(message: "cannot open \(path): \(message)")
        }
        sqlite3_busy_timeout(database, 5_000)
        do {
            try exec("PRAGMA foreign_keys = ON")
            try exec("PRAGMA journal_mode = WAL")
            try exec("PRAGMA synchronous = NORMAL")
            try exec("PRAGMA wal_autocheckpoint = 1000")
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
    }

    func exec(_ sql: String) throws {
        guard let database else { throw Failure(message: "database is closed") }
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &message) == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(message)
            throw Failure(message: text)
        }
    }

    /// Runs one statement. `bind` binds its parameters; `row` sees each result row until it returns false.
    func query(_ sql: String, bind: (OpaquePointer) throws -> Void, row: (OpaquePointer) throws -> Bool) throws -> Int {
        guard let database else { throw Failure(message: "database is closed") }
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        try bind(statement)
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_ROW {
                if try row(statement) { continue }
                break
            }
            if step == SQLITE_DONE { break }
            throw Failure(message: String(cString: sqlite3_errmsg(database)))
        }
        return Int(sqlite3_changes(database))
    }

    enum Parameter {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
        case bytes(UnsafeRawBufferPointer)
    }

    /// Binds one parameter; text and bytes are copied by SQLite, so the caller's buffers may go after the call.
    func bind(_ statement: OpaquePointer, index: Int32, _ parameter: Parameter) throws {
        let result: Int32
        switch parameter {
        case .null: result = sqlite3_bind_null(statement, index)
        case let .integer(number): result = sqlite3_bind_int64(statement, index, number)
        case let .real(number): result = sqlite3_bind_double(statement, index, number)
        case let .text(content):
            var text = content
            result = text.withUTF8 { buffer in
                if let base = buffer.baseAddress {
                    let chars = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
                    return sqlite3_bind_text(statement, index, chars, Int32(clamping: buffer.count), Self.transient)
                }
                return sqlite3_bind_text(statement, index, "", 0, Self.transient)
            }
        case let .bytes(bytes):
            result = sqlite3_bind_blob(statement, index, bytes.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32(bytes.count), Self.transient)
        }
        guard result == SQLITE_OK else { throw Failure(message: "cannot bind parameter \(index): \(result)") }
    }

    /// Closes the connection cleanly, folding the WAL back into the store. A killed process skips this.
    func close() {
        guard let database else { return }
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll()
        statementOrder.removeAll()
        sqlite3_exec(database, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
        sqlite3_close_v2(database)
        self.database = nil
    }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Failure(message: String(cString: sqlite3_errmsg(database)))
        }
        statements[sql] = statement
        statementOrder.append(sql)
        if statementOrder.count > Self.statementCacheLimit {
            let evicted = statementOrder.removeFirst()
            if let old = statements.removeValue(forKey: evicted) { sqlite3_finalize(old) }
        }
        return statement
    }
}
