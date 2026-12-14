import Foundation
import SQLite3

public enum SQLiteValue: Sendable, Equatable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    public var int64Value: Int64? {
        switch self {
        case .integer(let v): return v
        case .real(let v): return Int64(v)
        default: return nil
        }
    }

    public var intValue: Int? {
        int64Value.map(Int.init)
    }

    public var doubleValue: Double? {
        switch self {
        case .real(let v): return v
        case .integer(let v): return Double(v)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .text(let s) = self { return s }
        return nil
    }

    public var dataValue: Data? {
        if case .blob(let d) = self { return d }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}

public struct SQLiteRow: Sendable {
    public let columns: [String]
    public let values: [SQLiteValue]
    private let indexByName: [String: Int]

    public init(columns: [String], values: [SQLiteValue]) {
        self.columns = columns
        self.values = values
        var map: [String: Int] = [:]
        map.reserveCapacity(columns.count)
        for (idx, name) in columns.enumerated() {
            map[name] = idx
        }
        self.indexByName = map
    }

    public subscript(_ column: String) -> SQLiteValue {
        guard let idx = indexByName[column], idx < values.count else {
            return .null
        }
        return values[idx]
    }

    public func int64(_ column: String) -> Int64? { self[column].int64Value }
    public func int(_ column: String) -> Int? { self[column].intValue }
    public func double(_ column: String) -> Double? { self[column].doubleValue }
    public func string(_ column: String) -> String? { self[column].stringValue }
    public func data(_ column: String) -> Data? { self[column].dataValue }
}

public enum SQLiteOpenMode: Sendable {
    case readOnly
    case readWrite
    case readWriteCreate
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class SQLiteConnection {
    private var db: OpaquePointer?

    public init(path: String, mode: SQLiteOpenMode) throws {
        let flags: Int32
        switch mode {
        case .readOnly:
            flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        case .readWrite:
            flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX
        case .readWriteCreate:
            flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        }

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        if rc != SQLITE_OK {
            let message = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "SQLite open error (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw BrokenThumbsError.sqliteError(code: rc, message: message)
        }
        self.db = handle
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit {
        close()
    }

    public func close() {
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    public func execute(_ sql: String, bindings: [SQLiteValue] = []) throws {
        guard let db else { throw BrokenThumbsError.databaseClosed }
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepareRC == SQLITE_OK, let stmt else {
            throw currentError(code: prepareRC)
        }
        defer { sqlite3_finalize(stmt) }

        try bind(bindings, to: stmt)

        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_DONE {
                break
            } else if stepRC == SQLITE_ROW {
                continue
            } else {
                throw currentError(code: stepRC)
            }
        }
    }

    public func executeBatch(_ sql: String) throws {
        guard let db else { throw BrokenThumbsError.databaseClosed }
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg: String
            if let errPtr {
                msg = String(cString: errPtr)
                sqlite3_free(errPtr)
            } else {
                msg = String(cString: sqlite3_errmsg(db))
            }
            throw BrokenThumbsError.sqliteError(code: rc, message: msg)
        }
    }

    public func query(_ sql: String, bindings: [SQLiteValue] = []) throws -> [SQLiteRow] {
        guard let db else { throw BrokenThumbsError.databaseClosed }
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepareRC == SQLITE_OK, let stmt else {
            throw currentError(code: prepareRC)
        }
        defer { sqlite3_finalize(stmt) }

        try bind(bindings, to: stmt)

        let colCount = Int(sqlite3_column_count(stmt))
        var columns: [String] = []
        columns.reserveCapacity(colCount)
        for i in 0..<colCount {
            if let cName = sqlite3_column_name(stmt, Int32(i)) {
                columns.append(String(cString: cName))
            } else {
                columns.append("col_\(i)")
            }
        }

        var rows: [SQLiteRow] = []
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                var values: [SQLiteValue] = []
                values.reserveCapacity(colCount)
                for i in 0..<colCount {
                    let idx = Int32(i)
                    let colType = sqlite3_column_type(stmt, idx)
                    switch colType {
                    case SQLITE_NULL:
                        values.append(.null)
                    case SQLITE_INTEGER:
                        values.append(.integer(sqlite3_column_int64(stmt, idx)))
                    case SQLITE_FLOAT:
                        values.append(.real(sqlite3_column_double(stmt, idx)))
                    case SQLITE_TEXT:
                        if let ptr = sqlite3_column_text(stmt, idx) {
                            let length = Int(sqlite3_column_bytes(stmt, idx))
                            let buffer = UnsafeBufferPointer(start: ptr, count: length)
                            values.append(.text(String(decoding: buffer, as: UTF8.self)))
                        } else {
                            values.append(.text(""))
                        }
                    case SQLITE_BLOB:
                        let length = Int(sqlite3_column_bytes(stmt, idx))
                        if length > 0, let ptr = sqlite3_column_blob(stmt, idx) {
                            values.append(.blob(Data(bytes: ptr, count: length)))
                        } else {
                            values.append(.blob(Data()))
                        }
                    default:
                        values.append(.null)
                    }
                }
                rows.append(SQLiteRow(columns: columns, values: values))
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                throw currentError(code: stepRC)
            }
        }
        return rows
    }

    public func scalarInt64(_ sql: String, bindings: [SQLiteValue] = []) throws -> Int64? {
        let rows = try query(sql, bindings: bindings)
        return rows.first?.values.first?.int64Value
    }

    public func changes() -> Int {
        guard let db else { return 0 }
        return Int(sqlite3_changes(db))
    }

    public func lastInsertRowID() -> Int64 {
        guard let db else { return 0 }
        return sqlite3_last_insert_rowid(db)
    }

    private func bind(_ bindings: [SQLiteValue], to stmt: OpaquePointer) throws {
        for (offset, value) in bindings.enumerated() {
            let idx = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(stmt, idx)
            case .integer(let v):
                rc = sqlite3_bind_int64(stmt, idx, v)
            case .real(let v):
                rc = sqlite3_bind_double(stmt, idx, v)
            case .text(let s):
                rc = s.withCString { cStr in
                    sqlite3_bind_text(stmt, idx, cStr, -1, sqliteTransient)
                }
            case .blob(let data):
                rc = data.withUnsafeBytes { rawBuf in
                    sqlite3_bind_blob(stmt, idx, rawBuf.baseAddress, Int32(rawBuf.count), sqliteTransient)
                }
            }
            if rc != SQLITE_OK {
                throw currentError(code: rc)
            }
        }
    }

    private func currentError(code: Int32) -> BrokenThumbsError {
        let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "SQLite error (\(code))"
        return .sqliteError(code: code, message: message)
    }
}
