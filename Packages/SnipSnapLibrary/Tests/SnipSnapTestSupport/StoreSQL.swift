import Foundation
import SQLite3

/// Changes a test store's SQLite file the way another process, or damage, would.
public enum StoreSQL {
  public struct Failure: Error { public let message: String }

  public static func run(_ statements: [String], on storeURL: URL) throws {
    try withDatabase(storeURL) { try run(statements, in: $0) }
  }

  public static func run(_ statements: [String], in database: OpaquePointer) throws {
    for sql in statements where sqlite3_exec(database, sql, nil, nil, nil) != SQLITE_OK {
      throw Failure(message: "\(sql): \(String(cString: sqlite3_errmsg(database)))")
    }
  }

  public static func withDatabase<Value>(
    _ storeURL: URL, _ work: (OpaquePointer) throws -> Value
  ) throws -> Value {
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    guard sqlite3_open(storeURL.path, &database) == SQLITE_OK, let database else {
      throw Failure(message: "The store did not open")
    }
    sqlite3_busy_timeout(database, 5_000)
    return try work(database)
  }

  /// SQLite enforces unique IDs, so a duplicate needs the table's indexes gone.
  public static func duplicateFirstRow(of table: String, on storeURL: URL) throws {
    try withDatabase(storeURL) { database in
      let indexes = try strings(
        "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = '\(table)' AND sql IS NOT NULL",
        in: database)
      try run(
        indexes.map { "DROP INDEX \"\($0)\"" } + [
          "CREATE TEMP TABLE duplicate AS SELECT * FROM \(table) LIMIT 1",
          "UPDATE duplicate SET Z_PK = (SELECT MAX(Z_PK) + 1 FROM \(table))",
          "INSERT INTO \(table) SELECT * FROM duplicate",
        ], in: database)
    }
  }

  /// How the store defines its tables and indexes.
  public static func schema(on storeURL: URL) throws -> [String] {
    try withDatabase(storeURL) {
      try strings("SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name", in: $0)
    }
  }

  /// Takes back the last `duplicateFirstRow(of:on:)`.
  public static func removeLastRow(of table: String, on storeURL: URL) throws {
    try run(["DELETE FROM \(table) WHERE Z_PK = (SELECT MAX(Z_PK) FROM \(table))"], on: storeURL)
  }

  /// Every stored value in every table the app owns.
  public static func rows(on storeURL: URL) throws -> [String] {
    try withDatabase(storeURL) { database in
      let tables = try strings(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'ZSTORED%' ORDER BY name",
        in: database)
      return try tables.flatMap { table -> [String] in
        let values = try strings("SELECT name FROM pragma_table_info('\(table)')", in: database)
          .map { "quote(\"\($0)\")" }.joined(separator: " || ',' || ")
        return try strings("SELECT '\(table) ' || \(values) FROM \(table) ORDER BY 1", in: database)
      }
    }
  }

  public static func strings(_ sql: String, in database: OpaquePointer) throws -> [String] {
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
      throw Failure(message: "\(sql): \(String(cString: sqlite3_errmsg(database)))")
    }
    var values: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      values.append(String(cString: sqlite3_column_text(statement, 0)))
    }
    return values
  }
}
