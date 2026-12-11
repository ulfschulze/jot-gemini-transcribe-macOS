// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation
import SQLite3

enum SQLiteValue {
    case text(String)
    case double(Double)
    case int(Int64)
    case null

    static func optionalText(_ value: String?) -> SQLiteValue {
        value.map(SQLiteValue.text) ?? .null
    }

    static func optionalDouble(_ value: Double?) -> SQLiteValue {
        value.map(SQLiteValue.double) ?? .null
    }
}

struct SQLiteError: Error, CustomStringConvertible {
    let code: Int32
    let message: String
    var description: String { "SQLite error \(code): \(message)" }

    var isCorruption: Bool {
        code == SQLITE_CORRUPT || code == SQLITE_NOTADB
    }
}

struct SQLiteRow: ~Copyable {
    private let statement: OpaquePointer

    fileprivate init(_ statement: OpaquePointer) {
        self.statement = statement
    }

    func string(at column: Int32) -> String {
        optionalString(at: column) ?? ""
    }

    func optionalString(at column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else {
            return nil
        }
        // Per SQLite docs, call sqlite3_column_text before sqlite3_column_bytes
        // so embedded NUL bytes survive UTF-8 decoding intact.
        guard let pointer = sqlite3_column_text(statement, column) else {
            return ""
        }
        let byteCount = Int(sqlite3_column_bytes(statement, column))
        guard byteCount > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: byteCount), as: UTF8.self)
    }

    func optionalDouble(at column: Int32) -> Double? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_double(statement, column)
    }
}

/// Minimal wrapper over macOS's system libsqlite3; callers serialize access.
final class SQLiteConnection {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let handle: OpaquePointer

    init(path: String) throws {
        var pointer: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(path, &pointer, flags, nil)
        guard result == SQLITE_OK, let opened = pointer else {
            let message = pointer.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let pointer { sqlite3_close_v2(pointer) }
            throw SQLiteError(code: result, message: message)
        }
        self.handle = opened
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    func execute(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        defer { sqlite3_free(errorPointer) }
        guard result == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? lastErrorMessage()
            throw SQLiteError(code: result, message: message)
        }
    }

    func inTransaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func run(_ sql: String, bindings: [SQLiteValue] = []) throws {
        let statement = try prepare(sql, bindings: bindings)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else {
            throw SQLiteError(code: result, message: lastErrorMessage())
        }
    }

    func query<T>(
        _ sql: String,
        bindings: [SQLiteValue] = [],
        map: (borrowing SQLiteRow) -> T
    ) throws -> [T] {
        let statement = try prepare(sql, bindings: bindings)
        defer { sqlite3_finalize(statement) }
        var rows: [T] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_ROW {
                let row = SQLiteRow(statement)
                rows.append(map(row))
            } else if result == SQLITE_DONE {
                return rows
            } else {
                throw SQLiteError(code: result, message: lastErrorMessage())
            }
        }
    }

    private func prepare(_ sql: String, bindings: [SQLiteValue]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let prepared = statement else {
            throw SQLiteError(code: result, message: lastErrorMessage())
        }
        do {
            try bind(bindings, to: prepared)
            return prepared
        } catch {
            sqlite3_finalize(prepared)
            throw error
        }
    }

    private func bind(_ values: [SQLiteValue], to statement: OpaquePointer) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result = bindValue(value, at: index, in: statement)
            guard result == SQLITE_OK else {
                throw SQLiteError(code: result, message: lastErrorMessage())
            }
        }
    }

    private func bindValue(_ value: SQLiteValue, at index: Int32, in statement: OpaquePointer) -> Int32 {
        switch value {
        case .text(let string):
            let utf8 = Array(string.utf8)
            guard !utf8.isEmpty else {
                return sqlite3_bind_text(statement, index, "", 0, Self.transient)
            }
            return utf8.withUnsafeBytes { buffer in
                let base = buffer.bindMemory(to: CChar.self).baseAddress
                return sqlite3_bind_text(statement, index, base, Int32(utf8.count), Self.transient)
            }
        case .double(let number):
            return sqlite3_bind_double(statement, index, number)
        case .int(let number):
            return sqlite3_bind_int64(statement, index, number)
        case .null:
            return sqlite3_bind_null(statement, index)
        }
    }

    private func lastErrorMessage() -> String {
        String(cString: sqlite3_errmsg(handle))
    }
}
