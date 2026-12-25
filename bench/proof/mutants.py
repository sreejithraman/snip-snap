"""Adds every mutant to one tree. MUTANT=<name> turns one on, so one build proves them all."""
import pathlib, sys
root = pathlib.Path(sys.argv[1]) / "Packages/SnipSnapLibrary/Sources"
P, C = root / "SnipSnapPersistence", root / "SnipSnapCloud"
names = []
def edit(path, old, new, *mutants):
    text = path.read_text()
    assert text.count(old) == 1, (path.name, old, text.count(old))
    path.write_text(text.replace(old, new)); names.extend(mutants)
(P / "Mutant.swift").write_text('''import Foundation
import Synchronization
private let active = ProcessInfo.processInfo.environment["MUTANT"]
package func mutant(_ name: String) -> Bool { active == name }
package final class MutantBox<Value: Sendable>: Sendable {
  private let box: Mutex<Value?> = Mutex(nil)
  package init() {}
  package var value: Value? {
    get { box.withLock { $0 } }
    set { box.withLock { $0 = newValue } }
  }
}
''')
if sys.argv[2] == "loads":
    O, V = C / "CloudFullSyncPersistence+OutboundSend.swift", P / "SwiftDataSnipRecovery.swift"
    edit(V, "  /// Whether a conflict has no recovery review", """  package func oldReviewKeys(namespaceKey: CloudSyncNamespaceKey) throws -> Set<String> {
    let context = Self.makeContext(container: container!)
    return Set(try Self.recoveryReviews(namespaceKey: namespaceKey.rawValue, context: context).map(\\.conflictKey))
  }

  /// Whether a conflict has no recovery review""")
    edit(V, "    let reviewed = Set(try Self.recoveryReviews(", """    if mutant("no-conflict-is-an-issue") { return false }
    let reviewed = mutant("every-conflict-is-an-issue") ? [] : Set(try Self.recoveryReviews(""", "no-conflict-is-an-issue", "every-conflict-is-an-issue")
    edit(O, "    if stored.namespaceState.phase == .blocked\n      || hasUnreviewableConflict\n", """    let old = try await library.oldReviewKeys(namespaceKey: namespaceKey)
    let isIssue = mutant("conflicts-from-the-plan") ? stored.conflicts.contains { !old.contains($0.key) } : hasUnreviewableConflict
    if stored.namespaceState.phase == .blocked
      || isIssue
""", "conflicts-from-the-plan")
    edit(O, "    let plan = try await mutate { try await self.planWithinMutation() }\n", """    if mutant("extra-direct-read") { _ = try await library.cloudFullStorageSnapshot(namespaceKey: namespaceKey) }
    let plan = try await mutate { try await self.planWithinMutation() }
""", "extra-direct-read")
elif sys.argv[2] == "decode":
    F, O, S = C / "CloudSnipMatchProof.swift", C / "CloudFullSyncPersistence+OutboundSend.swift", C / "CloudFullSyncPersistence.swift"
    def drop(line, name): edit(F, "    " + line + "\n", '    if !mutant("%s") { %s }\n' % (name, line), name)
    drop("bytes.add(accepted.shadowData)", "no-shadow")
    drop("bytes.add(accepted.systemFields)", "no-system-fields")
    drop("bytes.add(local.id)", "no-id")
    drop("bytes.add(local.requestID)", "no-request-id")
    drop("bytes.add(local.createdAt)", "no-created")
    drop("bytes.add(local.originRaw)", "no-origin")
    drop("bytes.add(local.text)", "no-text")
    drop("bytes.add(local.isDone)", "no-done")
    drop("bytes.add(local.doneAt) { $0.add($1) }", "no-done-at")
    drop("bytes.add(local.pinnedAt) { $0.add($1) }", "no-pinned")
    drop("bytes.add(local.placement.listID)", "no-list")
    drop("bytes.add(local.placement.orderKey.data)", "no-order")
    drop("  bytes.add(source.windowTitle) { $0.add($1) }", "no-window")
    drop("    bytes.add(context.branchName) { $0.add($1) }", "no-branch")
    edit(F, "    add(value != nil)\n", '    if !mutant("nil-is-empty") { add(value != nil) }\n', "nil-is-empty")
    edit(F, "    add(UInt64(value.utf8.count))\n", '    if !mutant("no-length") { add(UInt64(value.utf8.count)) }\n', "no-length")
    edit(F, "    add(UInt64(value.count))\n", '    if !mutant("no-data-length") { add(UInt64(value.count)) }\n', "no-data-length")
    edit(S, "  private func clearEngineStateWithinMutation() async throws {\n    snipMatches = [:]\n",
      '  private func clearEngineStateWithinMutation() async throws {\n    if !mutant("keep-on-engine-reset") { snipMatches = [:] }\n', "keep-on-engine-reset")
    edit(O, "      snipMatches = [:]\n", '      if !mutant("keep-on-data-reset") { snipMatches = [:] }\n', "keep-on-data-reset")
    edit(O, "    let priorMatches = snipMatches\n", '    let priorMatches = mutant("shared-between-stores") ? (sharedMatches.value ?? [:]) : snipMatches\n', "shared-between-stores")
    edit(O, "    snipMatches = matches\n", '''    snipMatches = mutant("never-pruned") ? snipMatches.merging(matches) { $1 } : matches
    sharedMatches.value = snipMatches
''', "never-pruned")
    edit(O, "            let proof = CloudSnipMatchProof(\n              accepted: value, local: Self.snipFields(snip, accepted: nil))\n", """            var fields = Self.snipFields(snip, accepted: nil)
            if mutant("agent-context-not-passed") { fields.source?.agentContext = nil }
            if mutant("source-not-passed") { fields.source = nil }
            let proof = CloudSnipMatchProof(accepted: value, local: fields)
""", "agent-context-not-passed", "source-not-passed")
    edit(O, "            if priorMatches[id] == proof {\n",
      '            if priorMatches[id] == proof || (mutant("match-any-content") && priorMatches[id] != nil) {\n', "match-any-content")
    edit(O, "            proofs[id] = proof\n", '            proofs[id] = proof\n            if mutant("proof-before-compare") { deferredProofs[id] = proof }\n', "proof-before-compare")
    edit(O, "    var matches: [UUID: CloudSnipMatchProof] = [:]\n", "    var matches: [UUID: CloudSnipMatchProof] = [:]\n    var deferredProofs: [UUID: CloudSnipMatchProof] = [:]\n")
    edit(O, "    snipMatches = mutant(", "    matches.merge(deferredProofs) { $1 }\n    snipMatches = mutant(")
    edit(O, "    if let payloadZone {\n      let attachmentPlan", '    if let payloadZone, !(mutant("skip-files-when-matched") && matches.count == snips.count) {\n      let attachmentPlan', "skip-files-when-matched")
    edit(O, "extension CloudFullSyncPersistence {\n", "private let sharedMatches = MutantBox<[UUID: CloudSnipMatchProof]>()\n\nextension CloudFullSyncPersistence {\n")
else:
    A, R = P / "SwiftDataCloudAcceptedRows.swift", P / "StoredLibraryReader.swift"
    edit(A, "    return entities.sorted {", '    if mutant("no-sort") { return entities }\n    return entities.sorted {', "no-sort")
    edit(A, "    guard lhs.kind == rhs.kind else {", '    guard lhs.kind == rhs.kind || mutant("sort-ignores-kind") else {', "sort-ignores-kind")
    edit(A, "return lhs.kind.rawValue < rhs.kind.rawValue }", 'return mutant("kind-reversed") ? lhs.kind.rawValue > rhs.kind.rawValue : lhs.kind.rawValue < rhs.kind.rawValue }', "kind-reversed")
    edit(A, "{ left.lexicographicallyPrecedes($0) }", '''{
        mutant("id-last-byte-first") ? left.reversed().lexicographicallyPrecedes($0.reversed())
          : mutant("id-first-half") ? left.prefix(8).lexicographicallyPrecedes($0.prefix(8))
          : left.lexicographicallyPrecedes($0)
      }''', "id-last-byte-first", "id-first-half")
    edit(A, "      reader = nil\n", '''      if mutant("no-fallback") { throw error }
      if mutant("failure-reads-as-empty") { return [] }
      if !mutant("keep-failed-reader") { reader = nil }
''', "no-fallback", "failure-reads-as-empty", "keep-failed-reader")
    edit(A, "      diagnostics.record(\n", '      if !mutant("failure-not-reported") { diagnostics.record(\n', "failure-not-reported")
    edit(A, "error: error, visibility: .background))\n", "error: error, visibility: .background)) }\n")
    edit(A, "      entities = try current.acceptedEntities(namespaceKey: namespaceKey)\n", '''      let cached = readRows.value?[lockURL.path + namespaceKey]
      if mutant("keep-rows-between-reads"), let cached { entities = cached } else {
        entities = try current.acceptedEntities(namespaceKey: namespaceKey)
        readRows.value = [lockURL.path + namespaceKey: entities]
      }
''', "keep-rows-between-reads")
    edit(A, "extension SwiftDataSnipLibrary {\n", "private let readRows = MutantBox<[String: [CloudAcceptedEntity]]>()\n\nextension SwiftDataSnipLibrary {\n")
    edit(R, 'matching: NSPredicate(format: "namespaceKey == %@", namespaceKey), in: context',
      '''matching: mutant("every-account") ? nil : mutant("account-prefix")
        ? NSPredicate(format: "namespaceKey BEGINSWITH %@", namespaceKey)
        : NSPredicate(format: "namespaceKey == %@", namespaceKey), in: context''', "every-account", "account-prefix")
    edit(R, "dependencyListID: row.optionalUUID(dependencyListID)", 'dependencyListID: mutant("no-dependency") ? nil : row.optionalUUID(dependencyListID)', "no-dependency")
    edit(R, "deferredLocalMutation: waits ? deferred : nil", 'deferredLocalMutation: waits || mutant("change-always-kept") ? deferred : nil', "change-always-kept")
    edit(R, "wasMaterializedBeforeDeferral: deferred?.wasMaterializedBeforeDeferral ?? false", 'wasMaterializedBeforeDeferral: mutant("no-materialized") ? false : deferred?.wasMaterializedBeforeDeferral ?? false', "no-materialized")
    edit(R, "hasUnresolvedLegacyAbsence: deferred?.hasUnresolvedLegacyAbsence ?? false", 'hasUnresolvedLegacyAbsence: mutant("no-legacy-absence") ? false : deferred?.hasUnresolvedLegacyAbsence ?? false', "no-legacy-absence")
    edit(R, "graphRepair: deferred?.graphRepair", 'graphRepair: mutant("no-repair") ? nil : deferred?.graphRepair', "no-repair")
    edit(R, "      guard let value = optionalUUID(key) else { throw UnreadableRow() }\n", '      guard let value = optionalUUID(key) ?? (mutant("missing-id-is-made-up") ? UUID() : nil) else { throw UnreadableRow() }\n', "missing-id-is-made-up")
    T = pathlib.Path(sys.argv[1]) / "Packages/SnipSnapLibrary/Tests/SnipSnapPersistenceTests/CloudAcceptedRowReadTests.swift"
    edit(T, "        XCTAssertTrue(isReadable, name)\n", '        XCTAssertTrue(isReadable, name)\n        print("PROOF probe \\(name): SwiftData \\(objects.count) rows, plain \\(read.readyEntities.count + read.deferredEntities.count) rows")\n')
    edit(R, "        let revision = UInt64(exactly: try row.integer(localRevision))\n", '        let revision = mutant("negative-revision") ? UInt64(bitPattern: try row.integer(localRevision)) : UInt64(exactly: try row.integer(localRevision))\n', "negative-revision")
    edit(R, "        try JSONDecoder().decode(CloudDeferredLocalMutation.self, from: $0)\n", '''        if mutant("bad-change-ignored") { return try? JSONDecoder().decode(CloudDeferredLocalMutation.self, from: $0) }
        return try JSONDecoder().decode(CloudDeferredLocalMutation.self, from: $0)
''', "bad-change-ignored")
    edit(R, "let deferred = try row.optionalData(deferredMutationData).map {", "let deferred: CloudDeferredLocalMutation? = try row.optionalData(deferredMutationData).flatMap { data -> CloudDeferredLocalMutation? in")
    text = R.read_text(); R.write_text(text.replace("CloudDeferredLocalMutation.self, from: $0)", "CloudDeferredLocalMutation.self, from: data)"))
print("\n".join(names))
