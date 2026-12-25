"""Counts every fetch the persistence sources make, and times the batch commit."""
import pathlib, re, sys
root = pathlib.Path(sys.argv[1]) / "Packages/SnipSnapLibrary/Sources"
changed = 0
for path in sorted((root / "SnipSnapPersistence").glob("*.swift")):
    if path.name == "StoredLibraryReader.swift": continue  # Core Data, not a ModelContext.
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
    var spans: [String: (calls: Int, cpu: Double)] = [:]
    package var spanText: String {
      spans.sorted { $0.key < $1.key }
        .map { "\\($0.key)=\\($0.value.calls)x/" + String(format: "%.1f", $0.value.cpu) }.joined(separator: " ")
    }
  }
  package struct Span: Sendable {
    let begin = BenchCounters.cpu()
    package init() {}
    package func end(_ name: String) {
      let used = BenchCounters.cpu() - begin
      BenchCounters.values.withLock {
        let old = $0.spans[name] ?? (0, 0)
        $0.spans[name] = (old.calls + 1, old.cpu + used)
      }
    }
  }
  fileprivate static let values = Mutex(Values())

  package static func take() -> Values { values.withLock { defer { $0 = Values() }; return $0 } }

  static func fetched(_ table: String, _ rows: Int) {
    values.withLock {
      $0.rows += rows
      $0.fetches += 1
      let old = $0.byTable[table] ?? (0, 0)
      $0.byTable[table] = (old.fetches + 1, old.rows + rows)
    }
  }
  fileprivate static func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6 }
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

# Inclusive CPU spans. Those marked `both` exist on main too.
P, C = root / "SnipSnapPersistence", root / "SnipSnapCloud"
def edit(path, old, new, both=False):
    """Returns whether the tree has the anchor. An anchor every tree must have is asserted."""
    text = path.read_text()
    assert text.count(old) < 2 and (text.count(old) == 1 or not both), (path.name, old, text.count(old))
    if old not in text: print("no anchor:", path.name, old.strip().splitlines()[0]); return False
    path.write_text(text.replace(old, new))
    return True
def whole(path, signature, name, both=True):
    edit(path, signature, signature + '    let benchWhole = BenchCounters.Span()\n    defer { benchWhole.end("%s") }\n' % name, both)
S = P / "SwiftDataCloudFullRecordStorage.swift"
whole(S, """  package func cloudFullStorageSnapshot(
    namespaceKey: CloudSyncNamespaceKey
  ) throws -> CloudFullStorageSnapshot {
""", "rows")
fast = "try acceptedEntities(namespaceKey:" in S.read_text()
if fast: edit(S, "    let entities = try acceptedEntities(namespaceKey: namespaceKey, container: container)\n",
  '    let benchAccepted = BenchCounters.Span()\n    let entities = try acceptedEntities(namespaceKey: namespaceKey, container: container)\n    benchAccepted.end("rows.accepted")\n', True)
if not fast: edit(S, """    let records = try context.benchFetch(FetchDescriptor<StoredCloudEntityRecord>())
      .filter { $0.namespaceKey == namespaceKey }
    let entities = try records.map(Self.entity(from:)).sorted {
""", """    let benchFetch = BenchCounters.Span()
    let records = try context.benchFetch(FetchDescriptor<StoredCloudEntityRecord>())
      .filter { $0.namespaceKey == namespaceKey }
    benchFetch.end("rows.fetch")
    let benchMap = BenchCounters.Span()
    let benchMapped = try records.map(Self.entity(from:))
    benchMap.end("rows.map")
    let benchSort = BenchCounters.Span()
    let entities = benchMapped.sorted {
""", True)
if not fast: edit(S, "    let conflicts = try context.benchFetch(FetchDescriptor<StoredCloudFullConflict>())\n",
  '    benchSort.end("rows.sort")\n    let conflicts = try context.benchFetch(FetchDescriptor<StoredCloudFullConflict>())\n', True)
edit(S, "    let fullEnrollment = try Self.fullEnrollmentState(from: enrollment?.referencesData)\n",
  '    let benchEnrollment = BenchCounters.Span()\n    let fullEnrollment = try Self.fullEnrollmentState(from: enrollment?.referencesData)\n    benchEnrollment.end("rows.enrollment")\n', True)
L = P / "SwiftDataSnipLibrary.swift"
whole(L, "    seenRequestIDs: Set<UUID>\n  ) throws -> LoadedStore {\n", "library.load")
for result in ("", " -> SnipLibrarySnapshot"):
    whole(P / "SwiftDataCloudAttachmentStorage.swift",
      "    digestFile: @Sendable (URL) throws -> Data = AttachmentFileIO.digest(at:)\n  ) throws" + result + " {\n", "plan.reconcile", False)
O = C / "CloudFullSyncPersistence+OutboundSend.swift"
edit(O, "    let acceptedValues = stored.readyEntities + stored.deferredEntities\n",
  "    let benchDecode = BenchCounters.Span()\n    let acceptedValues = stored.readyEntities + stored.deferredEntities\n")
edit(O, "    if !corruptAccepted.isEmpty {\n", '    benchDecode.end("plan.decode")\n    let benchSets = BenchCounters.Span()\n    if !corruptAccepted.isEmpty {\n')
edit(O, "    for reference in eligible.sorted(by: Self.referenceOrder) {\n", """    benchSets.end("plan.sets")
    let benchSort = BenchCounters.Span()
    let benchOrder = eligible.sorted(by: Self.referenceOrder)
    benchSort.end("plan.sort")
    let benchCompare = BenchCounters.Span()
    for reference in benchOrder {
""")
edit(O, "    if let payloadZone {\n      let attachmentPlan = Self.attachmentOperations(\n",
  '    benchCompare.end("plan.compare")\n    if let payloadZone {\n      let attachmentPlan = Self.attachmentOperations(\n')
B = C / "CloudFullBatchPlanner.swift"
whole(B, "    outbound: CloudOutboundBatch?,\n    rawBatchData: Data\n  ) throws -> CloudFullBatchCommit {\n", "stage.planner")
edit(L, "  ) throws -> LoadedStore {\n    // Taken first", """  ) throws -> LoadedStore {
    let benchWhole = BenchCounters.Span()
    defer { benchWhole.end("library.read") }
    // Taken first""")
edit(L, "      rows = try current.rows()\n", """      let benchRows = BenchCounters.Span()
      rows = try current.rows()
      benchRows.end("library.read.rows")
""")
K = P / "SwiftDataCloudFullRecordBatchCommit.swift"
edit(K, "    let existing = try context.benchFetch(FetchDescriptor(\n", '    let benchAccepted = BenchCounters.Span()\n    let existing = try context.benchFetch(FetchDescriptor(\n')
edit(K, "    var batchDomains: Set<String> = []\n", '    benchAccepted.end("commit.accepted")\n    var batchDomains: Set<String> = []\n')
edit(K, "      try Self.resolveStoredListNames(context: context)\n", '      let benchFinal = BenchCounters.Span()\n      try Self.resolveStoredListNames(context: context)\n')
edit(K, "      let enrollment = batch.nextEnrollment ?? currentEnrollment.references\n", """      benchFinal.end("commit.final_load")
      let benchEnrollment = BenchCounters.Span()
      let enrollment = batch.nextEnrollment ?? currentEnrollment.references
""")
edit(K, "      context.delete(staged)\n", '      benchEnrollment.end("commit.enrollment")\n      context.delete(staged)\n')
edit(K, "      try context.save()\n      afterSave()\n", '      let benchSave = BenchCounters.Span()\n      try context.save()\n      benchSave.end("commit.save")\n      afterSave()\n')
tests = pathlib.Path(sys.argv[1]) / "Packages/SnipSnapLibrary/Tests"
for folder in tests.iterdir():  # Only the benchmark is built, so a tree builds sooner.
    if folder.name == "SnipSnapTestSupport": continue
    for path in folder.rglob("*.swift"): path.unlink()
    (folder / "Empty.swift").write_text("import XCTest\n")
bench, cloud = pathlib.Path(__file__).parent, tests / "SnipSnapCloudTests"
kept = (C / "CloudSnipMatchProof.swift").exists()
(cloud / "BatchApplyBench.swift").write_text((bench / "BatchApplyBench.swift").read_text())
(cloud / "ProofMemory.swift").write_text((bench / ("ProofMemory.swift" if kept else "NoProofMemory.swift")).read_text())
print("injected", changed, sys.argv[2], "proofs" if kept else "no proofs", "row read" if fast else "object read")
