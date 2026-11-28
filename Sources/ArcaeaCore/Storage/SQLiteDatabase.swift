import Foundation
import SQLite3

public enum SQLiteValue: Equatable, Sendable {
    case integer(Int64)
    case real(Double)
    case text(String)
    case null
}

public struct SQLiteError: Error, LocalizedError {
    public let code: Int32
    public let message: String
    public let operation: String

    public var errorDescription: String? {
        "SQLite \(operation) failed (\(code)): \(message)"
    }
}

public struct SQLiteRow {
    private let values: [String: SQLiteValue]

    fileprivate init(statement: OpaquePointer) {
        var values: [String: SQLiteValue] = [:]
        for column in 0..<sqlite3_column_count(statement) {
            let name = String(cString: sqlite3_column_name(statement, column))
            guard values[name] == nil else { continue }

            switch sqlite3_column_type(statement, column) {
            case SQLITE_INTEGER:
                values[name] = .integer(sqlite3_column_int64(statement, column))
            case SQLITE_FLOAT:
                values[name] = .real(sqlite3_column_double(statement, column))
            case SQLITE_TEXT:
                if let bytes = sqlite3_column_text(statement, column) {
                    let count = Int(sqlite3_column_bytes(statement, column))
                    values[name] = .text(String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self))
                }
            default:
                values[name] = SQLiteValue.null
            }
        }
        self.values = values
    }

    public func int64(_ name: String) -> Int64? {
        guard case let .integer(value)? = values[name] else { return nil }
        return value
    }

    public func int(_ name: String) -> Int? {
        int64(name).flatMap { Int(exactly: $0) }
    }

    public func double(_ name: String) -> Double? {
        switch values[name] {
        case let .real(value)?: return value
        case let .integer(value)?: return Double(value)
        default: return nil
        }
    }

    public func string(_ name: String) -> String? {
        guard case let .text(value)? = values[name] else { return nil }
        return value
    }
}

/// A single SQLite connection. Keep operations on one caller-controlled executor.
public final class SQLiteDatabase {
    private let handle: OpaquePointer

    public init(path: String, readOnly: Bool) throws {
        var connection: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let result = sqlite3_open_v2(path, &connection, flags, nil)
        guard result == SQLITE_OK, let connection else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) }
                ?? String(cString: sqlite3_errstr(result))
            if let connection { sqlite3_close_v2(connection) }
            throw SQLiteError(code: result, message: message, operation: "open")
        }
        handle = connection
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    /// Executes one SQL statement and discards any rows it returns.
    public func execute(_ sql: String, bindings: [SQLiteValue] = []) throws {
        try run(sql, bindings: bindings) { _ in }
    }

    /// Maps rows returned by one SQL statement.
    public func query<T>(
        _ sql: String,
        bindings: [SQLiteValue] = [],
        map: (SQLiteRow) throws -> T
    ) throws -> [T] {
        var rows: [T] = []
        try run(sql, bindings: bindings) { statement in
            rows.append(try map(SQLiteRow(statement: statement)))
        }
        return rows
    }

    public func transaction<T>(immediate: Bool = false, _ body: () throws -> T) throws -> T {
        try execute(immediate ? "BEGIN IMMEDIATE" : "BEGIN TRANSACTION")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func quickCheck() throws -> Bool {
        try query("PRAGMA quick_check") { $0.string("quick_check") } == ["ok"]
    }

    public var userVersion: Int32 {
        get throws {
            let versions = try query("PRAGMA user_version") { $0.int64("user_version") }
            guard let rawVersion = versions.first ?? nil, let version = Int32(exactly: rawVersion) else {
                throw SQLiteError(code: SQLITE_ERROR, message: "Expected a 32-bit user_version", operation: "query")
            }
            return version
        }
    }

    private func run(
        _ sql: String,
        bindings: [SQLiteValue],
        visitRow: (OpaquePointer) throws -> Void
    ) throws {
        var prepared: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &prepared, nil)
        defer { sqlite3_finalize(prepared) }
        try check(result, operation: "prepare")
        guard let statement = prepared else {
            throw SQLiteError(code: SQLITE_MISUSE, message: "Expected a SQL statement", operation: "prepare")
        }
        let parameterCount = Int(sqlite3_bind_parameter_count(statement))
        guard bindings.count == parameterCount else {
            throw SQLiteError(
                code: SQLITE_RANGE,
                message: "Expected \(parameterCount) bindings, received \(bindings.count)",
                operation: "bind"
            )
        }
        for (offset, value) in bindings.enumerated() {
            try bind(value, at: Int32(offset + 1), to: statement)
        }

        while true {
            let result = sqlite3_step(statement)
            switch result {
            case SQLITE_ROW:
                try visitRow(statement)
            case SQLITE_DONE:
                return
            default:
                throw SQLiteError(code: result, message: String(cString: sqlite3_errmsg(handle)), operation: "step")
            }
        }
    }

    private func bind(_ value: SQLiteValue, at index: Int32, to statement: OpaquePointer) throws {
        let result: Int32
        switch value {
        case let .integer(value):
            result = sqlite3_bind_int64(statement, index, value)
        case let .real(value):
            result = sqlite3_bind_double(statement, index, value)
        case let .text(value):
            let utf8 = value.utf8CString
            guard let byteCount = Int32(exactly: utf8.count - 1) else {
                throw SQLiteError(code: SQLITE_TOOBIG, message: "Text binding exceeds the SQLite length limit", operation: "bind")
            }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            result = utf8.withUnsafeBufferPointer {
                sqlite3_bind_text(statement, index, $0.baseAddress, byteCount, transient)
            }
        case .null:
            result = sqlite3_bind_null(statement, index)
        }
        try check(result, operation: "bind")
    }

    private func check(_ result: Int32, operation: String) throws {
        guard result == SQLITE_OK else {
            throw SQLiteError(code: result, message: String(cString: sqlite3_errmsg(handle)), operation: operation)
        }
    }
}
