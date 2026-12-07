import Foundation
import SQLite3

/// 零依赖轻量 SQLite 参数绑定值。
enum SQLValue {
    case text(String)
    case int(Int)
    case int64(Int64)
    case bool(Bool)
    case blob(Data)
    case null

    static func opt(_ value: String?) -> SQLValue { value.map(Self.text) ?? .null }
    static func opt(_ value: Int?) -> SQLValue { value.map(Self.int) ?? .null }
    static func opt(_ value: Int64?) -> SQLValue { value.map(Self.int64) ?? .null }
}

/// 零依赖轻量 SQLite 结果行读取器。
struct SQLRow {
    let stmt: OpaquePointer

    func text(_ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: ptr)
    }

    func optText(_ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: ptr)
    }

    func int(_ idx: Int32) -> Int {
        Int(sqlite3_column_int64(stmt, idx))
    }

    func optInt(_ idx: Int32) -> Int? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, idx))
    }

    func int64(_ idx: Int32) -> Int64 {
        sqlite3_column_int64(stmt, idx)
    }

    func optInt64(_ idx: Int32) -> Int64? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, idx)
    }

    func bool(_ idx: Int32) -> Bool {
        sqlite3_column_int(stmt, idx) != 0
    }

    func blob(_ idx: Int32) -> Data {
        guard let ptr = sqlite3_column_blob(stmt, idx) else { return Data() }
        return Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, idx)))
    }

    func isNull(_ idx: Int32) -> Bool {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL
    }
}

extension Database {
    func transaction(_ body: () throws -> Void) throws {
        try executeScript("BEGIN IMMEDIATE;", on: writeDB)
        do {
            try body()
            try executeScript("COMMIT;", on: writeDB)
        } catch {
            try? executeScript("ROLLBACK;", on: writeDB)
            throw error
        }
    }

    func executeScript(_ sql: String, on db: OpaquePointer?) throws {
        guard let db else { throw DatabaseWriteError.sqlite("数据库未打开") }
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite 错误"
            sqlite3_free(errMsg)
            throw DatabaseWriteError.sqlite(msg)
        }
    }

    func exec(_ sql: String, _ params: [SQLValue] = [], on db: OpaquePointer? = nil) throws {
        let conn = db ?? writeDB
        guard let conn else { throw DatabaseWriteError.sqlite("数据库未打开") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(conn, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw databaseError("SQL 预编译失败: \(sql)", connection: conn)
        }
        defer { sqlite3_finalize(stmt) }
        bind(params, to: stmt)
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE && rc != SQLITE_ROW {
            throw databaseError("SQL 执行失败 (\(rc))", connection: conn)
        }
    }

    @discardableResult
    func execChanges(_ sql: String, _ params: [SQLValue] = [], on db: OpaquePointer? = nil) -> Int32 {
        let conn = db ?? writeDB
        guard let conn else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(conn, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bind(params, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
        return sqlite3_changes(conn)
    }

    func query<T>(_ sql: String, _ params: [SQLValue] = [], on db: OpaquePointer?, _ map: (SQLRow) -> T) -> [T] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(params, to: stmt)
        let row = SQLRow(stmt: stmt)
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(map(row))
        }
        return out
    }

    func queryThrowing<T>(_ sql: String, _ params: [SQLValue] = [], on db: OpaquePointer?, _ map: (SQLRow) -> T) throws -> [T] {
        guard let db else { throw DatabaseWriteError.sqlite("数据库未打开") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw databaseError("SQL 预编译失败: \(sql)", connection: db)
        }
        defer { sqlite3_finalize(stmt) }
        bind(params, to: stmt)
        let row = SQLRow(stmt: stmt)
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(map(row))
        }
        return out
    }

    func queryOne<T>(_ sql: String, _ params: [SQLValue] = [], on db: OpaquePointer?, _ map: (SQLRow) -> T) -> T? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bind(params, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return map(SQLRow(stmt: stmt))
    }

    func queryOneThrowing<T>(_ sql: String, _ params: [SQLValue] = [], on db: OpaquePointer?, _ map: (SQLRow) -> T) throws -> T? {
        guard let db else { throw DatabaseWriteError.sqlite("数据库未打开") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw databaseError("SQL 预编译失败: \(sql)", connection: db)
        }
        defer { sqlite3_finalize(stmt) }
        bind(params, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return map(SQLRow(stmt: stmt))
    }

    func databaseError(_ prefix: String, connection: OpaquePointer?) -> DatabaseWriteError {
        let detail = connection.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? ""
        return .sqlite(detail.isEmpty ? prefix : "\(prefix): \(detail)")
    }

    private func bind(_ params: [SQLValue], to stmt: OpaquePointer) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, val) in params.enumerated() {
            let pos = Int32(idx + 1)
            switch val {
            case .text(let s):
                sqlite3_bind_text(stmt, pos, s, -1, transient)
            case .int(let v):
                sqlite3_bind_int64(stmt, pos, Int64(v))
            case .int64(let v):
                sqlite3_bind_int64(stmt, pos, v)
            case .bool(let b):
                sqlite3_bind_int(stmt, pos, b ? 1 : 0)
            case .blob(let d):
                _ = d.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, pos, raw.baseAddress, Int32(d.count), transient)
                }
            case .null:
                sqlite3_bind_null(stmt, pos)
            }
        }
    }

    // MARK: - 通用 JSON 状态文件读写与时间格式

    func saveJSONFile<T: Encodable>(_ value: T, name: String) {
        if let data = try? JSONEncoder().encode(value) {
            try? data.write(to: dataDir.appendingPathComponent(name), options: .atomic)
        }
    }

    func loadJSONFile<T: Decodable>(_ type: T.Type, name: String) -> T? {
        guard let data = try? Data(contentsOf: dataDir.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func removeJSONFile(name: String) {
        try? FileManager.default.removeItem(at: dataDir.appendingPathComponent(name))
    }

    static func escapeLike(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}
