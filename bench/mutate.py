"""mutate.py <name>: breaks one safeguard. mutate.py list: names them."""
import subprocess, sys
S="Packages/SnipSnapLibrary/Sources/SnipSnapPersistence/"
L,R,C,D=S+"SwiftDataSnipLibrary.swift",S+"StoredLibraryRows.swift",S+"LibraryReadCache.swift",S+"StoredLibraryReader.swift"
M={
 "order-records-not-updated":(L,"          updated[id] = value\n","          _ = value\n"),
 "order-records-not-added":(L,"          added.append(value)\n",""),
 "unused-order-records-kept":(L,"      removedIDs = Set(stored.keys)\n","      removedIDs = []\n"),
 "every-order-record-updated":(L,"        if current.orderKeyData != value.orderKey.data || current.desiredName != value.desiredName {","        if current.orderKeyData.count >= 0 {"),
 "duplicate-rows-accepted":(R,"      guard updateValue(value, forKey: key) == nil else { throw SnipLibraryError.invalidStore }","      updateValue(value, forKey: key)"),
 "only-first-group-fetched":(R,"stride(from: 0, to: keys.count, by: keysPerFetch)","stride(from: 0, to: min(keys.count, 1), by: keysPerFetch)"),
 "no-fallback":(L,"      return try load(context: makeContext(container: container), seenRequestIDs: seenRequestIDs)\n    }\n    let loaded","      throw error\n    }\n    let loaded"),
 "silent-fallback":(L,"      diagnostics.record(\n        .failure(operation: \"library.fast_read\", error: error, visibility: .background))\n",""),
 "always-objects":(L,"      rows = try current.rows()\n","      _ = current; throw SnipLibraryError.storeUnavailable\n"),
 "missing-value-becomes-empty":(D,"      guard let value = optionalText(key) else { throw UnreadableRow() }\n      return value\n","      return optionalText(key) ?? \"\"\n"),
 "log-ignored":(C,"    log = File(storeURL.path + \"-wal\").flatMap { $0.size > 0 ? $0 : nil }","    log = nil"),
 "change-time-ignored":(C,"      changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]","      changed = []"),
 "replaced-file-accepted":(C,"      revision.main.isSameFile(as: openedFile)\n","      revision.main.isSameFile(as: openedFile) || true\n"),
 "revision-after-read":(L,"      state: try rows.state(seenRequestIDs: []), rows: rows, revision: revision\n","      state: try rows.state(seenRequestIDs: []), rows: rows, revision: reuse?.revision()\n"),
 "never-reused":(C,"    return entry.loaded\n","    _ = entry; return nil\n"),
}
if sys.argv[1]=="list": print("\n".join(M)); sys.exit()
f,a,b=M[sys.argv[1]]; s=open(f).read(); assert s.count(a)==1,(sys.argv[1],s.count(a)); open(f,"w").write(s.replace(a,b))
