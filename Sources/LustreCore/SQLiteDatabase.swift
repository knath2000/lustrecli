import CSQLite
import Foundation

/// A small synchronous SQLite connection. It is deliberately not `Sendable`: each connection is
/// owned by exactly one store actor, which makes every call on it a transaction boundary.
final class SQLiteDatabase {
    enum Value {
        case text(String)
        case blob(Data)
        case real(Double)
        case integer(Int64)
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func blob(_ column: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }

        func integer(_ column: Int32) -> Int64 {
            sqlite3_column_int64(statement, column)
        }
    }

    private let connection: OpaquePointer

    init(url: URL, schema: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &opened, flags, nil) == SQLITE_OK, let opened else {
            sqlite3_close(opened)
            throw JobStoreError.sqlite("Unable to open the database \(url.lastPathComponent).")
        }
        connection = opened
        guard sqlite3_exec(connection, schema, nil, nil, nil) == SQLITE_OK else { throw lastError() }
    }

    deinit {
        sqlite3_close(connection)
    }

    /// Runs a statement that returns no rows, and reports how many rows it changed.
    @discardableResult
    func execute(_ sql: String, _ values: Value...) throws -> Int {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError() }
        return Int(sqlite3_changes(connection))
    }

    func query<T>(_ sql: String, _ values: Value..., map: (Row) throws -> T) throws -> [T] {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var results: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: results.append(try map(Row(statement: statement)))
            case SQLITE_DONE: return results
            default: throw lastError()
            }
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else { throw lastError() }
        for (index, value) in zip(Int32(1)..., values) {
            let status = switch value {
            case .text(let text): sqlite3_bind_text(prepared, index, text, -1, Self.transient)
            case .blob(let data): data.withUnsafeBytes { sqlite3_bind_blob(prepared, index, $0.baseAddress, Int32(data.count), Self.transient) }
            case .real(let number): sqlite3_bind_double(prepared, index, number)
            case .integer(let number): sqlite3_bind_int64(prepared, index, number)
            }
            guard status == SQLITE_OK else {
                defer { sqlite3_finalize(prepared) }
                throw lastError()
            }
        }
        return prepared
    }

    private func lastError() -> JobStoreError {
        .sqlite(String(cString: sqlite3_errmsg(connection)))
    }

    /// Tells SQLite to copy bound bytes before the binding call returns.
    private static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }
}
