import Foundation
import SQLite3

/// Low-level SQLite3 binding, extraction, transaction, and error-mapping helpers for `WorkspaceStore`.
enum WorkspaceSQLite {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    // Extended constraint macros in <sqlite3.h> use C bit-shifts not auto-imported into Swift.
    private static let constraintCheck: Int32 = SQLITE_CONSTRAINT | (1 << 8)
    private static let constraintForeignKey: Int32 = SQLITE_CONSTRAINT | (3 << 8)
    private static let constraintPrimaryKey: Int32 = SQLITE_CONSTRAINT | (6 << 8)
    private static let constraintUnique: Int32 = SQLITE_CONSTRAINT | (8 << 8)

    static func mapError(code: Int32, db: OpaquePointer?) -> WorkspaceStoreError {
        let extended = db.map { sqlite3_extended_errcode($0) } ?? code
        switch extended {
        case constraintForeignKey:
            return .foreignKeyViolation
        case constraintUnique, constraintPrimaryKey:
            return .uniqueConstraintViolation
        case constraintCheck:
            return .checkConstraintViolation
        default:
            let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown error"
            return .database(extended, message)
        }
    }

    static func exec(_ sql: String, on db: OpaquePointer) throws {
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else {
            throw mapError(code: code, db: db)
        }
    }

    static func inTransaction<T>(on db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE", on: db)
        do {
            let value = try body()
            try exec("COMMIT", on: db)
            return value
        } catch {
            try? exec("ROLLBACK", on: db)
            throw error
        }
    }

    static func prepare(_ sql: String, on db: OpaquePointer) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard code == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            throw mapError(code: code, db: db)
        }
        return stmt
    }

    static func stepDone(_ stmt: OpaquePointer, on db: OpaquePointer) throws {
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else {
            throw mapError(code: code, db: db)
        }
    }

    static func bind(_ value: String, at index: Int32, to stmt: OpaquePointer, db: OpaquePointer) throws {
        let count = Int32(value.utf8.count)
        let code = value.withCString { sqlite3_bind_text(stmt, index, $0, count, transient) }
        guard code == SQLITE_OK else { throw mapError(code: code, db: db) }
    }

    static func bind(_ value: String?, at index: Int32, to stmt: OpaquePointer, db: OpaquePointer) throws {
        if let value {
            try bind(value, at: index, to: stmt, db: db)
        } else {
            let code = sqlite3_bind_null(stmt, index)
            guard code == SQLITE_OK else { throw mapError(code: code, db: db) }
        }
    }

    static func bind(_ value: Int64, at index: Int32, to stmt: OpaquePointer, db: OpaquePointer) throws {
        let code = sqlite3_bind_int64(stmt, index, value)
        guard code == SQLITE_OK else { throw mapError(code: code, db: db) }
    }

    static func bind(_ value: Int, at index: Int32, to stmt: OpaquePointer, db: OpaquePointer) throws {
        try bind(Int64(value), at: index, to: stmt, db: db)
    }

    static func bind(_ value: Int?, at index: Int32, to stmt: OpaquePointer, db: OpaquePointer) throws {
        if let value {
            try bind(Int64(value), at: index, to: stmt, db: db)
        } else {
            let code = sqlite3_bind_null(stmt, index)
            guard code == SQLITE_OK else { throw mapError(code: code, db: db) }
        }
    }

    static func bind(_ value: Bool, at index: Int32, to stmt: OpaquePointer, db: OpaquePointer) throws {
        let code = sqlite3_bind_int(stmt, index, value ? 1 : 0)
        guard code == SQLITE_OK else { throw mapError(code: code, db: db) }
    }

    static func bind(_ value: Date, at index: Int32, to stmt: OpaquePointer, db: OpaquePointer) throws {
        let stamp = value.timeIntervalSince1970
        guard stamp.isFinite else {
            throw WorkspaceStoreError.invalidInput("timestamp is not finite")
        }
        let code = sqlite3_bind_double(stmt, index, stamp)
        guard code == SQLITE_OK else { throw mapError(code: code, db: db) }
    }

    static func bind(_ value: Date?, at index: Int32, to stmt: OpaquePointer, db: OpaquePointer) throws {
        if let value {
            try bind(value, at: index, to: stmt, db: db)
        } else {
            let code = sqlite3_bind_null(stmt, index)
            guard code == SQLITE_OK else { throw mapError(code: code, db: db) }
        }
    }

    static func bind(_ value: Data?, at index: Int32, to stmt: OpaquePointer, db: OpaquePointer) throws {
        let code: Int32
        if let value {
            code = value.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(value.count), transient)
            }
        } else {
            code = sqlite3_bind_null(stmt, index)
        }
        guard code == SQLITE_OK else { throw mapError(code: code, db: db) }
    }

    static func string(_ stmt: OpaquePointer, _ col: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, col) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(sqlite3_column_bytes(stmt, col))), as: UTF8.self)
    }

    static func optionalString(_ stmt: OpaquePointer, _ col: Int32) -> String? {
        sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : string(stmt, col)
    }

    static func optionalInt(_ stmt: OpaquePointer, _ col: Int32) -> Int? {
        sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, col))
    }

    static func date(_ stmt: OpaquePointer, _ col: Int32) -> Date {
        Date(timeIntervalSince1970: sqlite3_column_double(stmt, col))
    }

    static func optionalDate(_ stmt: OpaquePointer, _ col: Int32) -> Date? {
        sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : date(stmt, col)
    }

    static func optionalData(_ stmt: OpaquePointer, _ col: Int32) -> Data? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL else { return nil }
        let length = Int(sqlite3_column_bytes(stmt, col))
        guard length > 0, let ptr = sqlite3_column_blob(stmt, col) else { return Data() }
        return Data(bytes: ptr, count: length)
    }

    static func encodeStringArray(_ values: [String]) throws -> String {
        let data = try JSONEncoder().encode(values)
        return String(decoding: data, as: UTF8.self)
    }

    static func decodeStringArray(_ raw: String) -> [String] {
        guard !raw.isEmpty, let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return decoded
    }

    static func requireNonEmpty(_ value: String, field: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceStoreError.invalidInput("\(field) must not be empty")
        }
    }

    static func validateLimit(_ limit: Int) throws {
        guard (1...100_000).contains(limit) else {
            throw WorkspaceStoreError.invalidInput("limit out of bounds (\(limit))")
        }
    }
}
