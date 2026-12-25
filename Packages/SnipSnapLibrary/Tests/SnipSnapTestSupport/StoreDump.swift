import Foundation
import SQLite3

/// Every row the app stores, read straight from the store's SQLite file.
package enum StoreDump {
  struct Failure: Error { let message: String }

  /// One sorted line per row. Core Data's own bookkeeping columns are left out.
  package static func lines(_ storeURL: URL, blob: (Data) -> String = { $0.base64EncodedString() }) throws -> [String] {
    try withDatabase(storeURL) { database in
      var tables: [String] = []
      try query(database, "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'ZSTORED%'") {
        tables.append(String(cString: sqlite3_column_text($0, 0)))
      }
      guard !tables.isEmpty else { throw Failure(message: "no stored tables") }
      var lines: [String] = []
      for table in tables {
        try query(database, "SELECT * FROM \(table)") { row in
          var fields = [table]
          for column in 0..<sqlite3_column_count(row) {
            let name = String(cString: sqlite3_column_name(row, column))
            guard !name.hasPrefix("Z_") else { continue }
            fields.append("\(name)=\(value(row, column, blob: blob))")
          }
          lines.append(fields.joined(separator: " "))
        }
      }
      return lines.sorted()
    }
  }

  package static func execute(_ storeURL: URL, _ statements: [String]) throws {
    try withDatabase(storeURL) { database in
      for statement in statements { try query(database, statement) { _ in } }
    }
  }

  package static func strings(_ storeURL: URL, _ sql: String) throws -> [String] {
    try withDatabase(storeURL) { database in
      var values: [String] = []
      try query(database, sql) { values.append(String(cString: sqlite3_column_text($0, 0))) }
      return values
    }
  }

  private static func withDatabase<Value>(_ url: URL, _ work: (OpaquePointer) throws -> Value) throws -> Value {
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
      throw Failure(message: "cannot open the store")
    }
    sqlite3_busy_timeout(database, 5_000)
    return try work(database)
  }

  private static func query(
    _ database: OpaquePointer, _ sql: String, _ row: (OpaquePointer) -> Void
  ) throws {
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw Failure(message: "\(sql): \(String(cString: sqlite3_errmsg(database)))")
    }
    var status = sqlite3_step(statement)
    while status == SQLITE_ROW {
      row(statement)
      status = sqlite3_step(statement)
    }
    guard status == SQLITE_DONE else {
      throw Failure(message: "\(sql): \(String(cString: sqlite3_errmsg(database)))")
    }
  }

  private static func value(_ row: OpaquePointer, _ column: Int32, blob: (Data) -> String) -> String {
    switch sqlite3_column_type(row, column) {
    case SQLITE_NULL: "null"
    case SQLITE_BLOB:
      blob(sqlite3_column_blob(row, column).map {
        Data(bytes: $0, count: Int(sqlite3_column_bytes(row, column)))
      } ?? Data())
    default: String(cString: sqlite3_column_text(row, column))
    }
  }
}
