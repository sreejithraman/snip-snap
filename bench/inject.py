"""Counts every fetch the persistence sources make, and times the batch commit."""
import pathlib, re, sys
root = pathlib.Path(sys.argv[1]) / "Packages/SnipSnapLibrary/Sources"
changed = 0
for path in sorted((root / "SnipSnapPersistence").glob("*.swift")):
    text = path.read_text()
    new, count = re.subn(r"\bcontext\.fetch\(", "context.benchFetch(", text)
    if path.name in ("StoredSnipPinRecord.swift", "StoredSnipDoneRecord.swift"):
        new, extra = re.subn(r"\btry fetch\(", "try benchFetch(", new)
        count += extra
    if count:
        changed += count
        path.write_text(new)
assert changed > 60, changed
apply = root / "SnipSnapCloud/CloudFullSyncPersistence+FetchApply.swift"
text = apply.read_text()
anchor = "  func commitStagedBatch(_ batch: CloudFullBatchCommit) async throws {\n"
assert text.count(anchor) == 1
apply.write_text(text.replace(anchor, anchor + "    BenchCounters.beginCommit()\n    defer { BenchCounters.endCommit() }\n"))
(root / "SnipSnapPersistence/BenchCounters.swift").write_text('''
import Darwin
import Foundation
import SwiftData
import Synchronization

package enum BenchCounters {
  package struct Commit: Sendable {
    package var rows = 0, fetches = 0
    package var cpu = 0.0, wall = 0.0
    package var tables = ""
  }
  package struct Values: Sendable {
    package var rows = 0, fetches = 0
    package var commits: [Commit] = []
    var byTable: [String: (fetches: Int, rows: Int)] = [:]
    var start: (cpu: Double, wall: Double, rows: Int, fetches: Int) = (0, 0, 0, 0)
  }
  private static let values = Mutex(Values())

  package static func take() -> Values { values.withLock { defer { $0 = Values() }; return $0 } }

  static func fetched(_ table: String, _ rows: Int) {
    values.withLock {
      $0.rows += rows
      $0.fetches += 1
      let old = $0.byTable[table] ?? (0, 0)
      $0.byTable[table] = (old.fetches + 1, old.rows + rows)
    }
  }
  private static func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6 }
  private static func wall() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6 }

  package static func beginCommit() {
    values.withLock {
      $0.byTable = [:]
      $0.start = (cpu(), wall(), $0.rows, $0.fetches)
    }
  }
  package static func endCommit() {
    values.withLock { value in
      var commit = Commit()
      commit.cpu = cpu() - value.start.cpu
      commit.wall = wall() - value.start.wall
      commit.rows = value.rows - value.start.rows
      commit.fetches = value.fetches - value.start.fetches
      commit.tables = value.byTable.sorted { $0.value.rows > $1.value.rows }
        .map { "\\($0.key)=\\($0.value.fetches)x/\\($0.value.rows)" }.joined(separator: " ")
      value.commits.append(commit)
    }
  }
}

extension ModelContext {
  func benchFetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> [T] {
    let rows = try fetch(descriptor)
    BenchCounters.fetched(String(describing: T.self), rows.count)
    return rows
  }
}
''')
print("injected", changed)
