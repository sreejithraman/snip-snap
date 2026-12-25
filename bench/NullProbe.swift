import Foundation
import SnipSnapCore
import SwiftData
import XCTest

@testable import SnipSnapPersistence

/// Throwaway: what SwiftData does with a missing required value, read in a process that may crash.
final class NullProbe: XCTestCase {
  func testNull() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("Null-\(UUID())/snips.store")
    do {
      let library = try SwiftDataSnipLibrary(storeURL: url)
      _ = try await library.perform(.restore(snips: [Snip(content: "x", origin: .quickEntry)]), sortedBy: .manual)
    }
    let column = ProcessInfo.processInfo.environment["NULL_COLUMN"]!
    try StoreSQL.run(["UPDATE ZSTOREDSNIPRECORD SET \(column) = NULL"], on: url)
    print("NULL \(column) opening")
    do {
      let library = try SwiftDataSnipLibrary(storeURL: url, readsOnOpen: false)
      let read = try await library.checkedSnapshot(sortedBy: .manual)
      print("NULL \(column) accepted content=\(read.snips.map(\.content)) created=\(read.snips.map(\.createdAt))")
    } catch { print("NULL \(column) refused \(error)") }
  }
}
