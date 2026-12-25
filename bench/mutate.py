"""Throwaway. Breaks one safeguard at a time.

mutate.py list <layer>        names that layer's breaks
mutate.py apply <name>        edits the working tree
mutate.py check <layer> <sha> requires every break of a layer to match once in that commit
"""
import subprocess
import sys

S = "Packages/SnipSnapLibrary/Sources/SnipSnapPersistence/"
Y = S + "SwiftDataSyncModePersistence+Library.swift"
L = S + "SwiftDataSnipLibrary.swift"
R = S + "StoredLibraryRows.swift"
C = S + "LibraryReadCache.swift"
D = S + "StoredLibraryReader.swift"

M = {
    "554-3_revision-always-advances": (1, Y,
        "      if mayChangeStore() { activeStoreRevision += 1 }",
        "      activeStoreRevision += 1"),
    "554-3_revision-never-advances": (1, Y,
        "      if mayChangeStore() { activeStoreRevision += 1 }", ""),
    "554-P2_refused-command-reads-again": (1, Y,
        "      if decision.wasAsked {", "      if decision.wasAsked, false {"),
    "554-P2_cancelled-command-reads": (1, Y, "!(error is CancellationError)", "true"),
    "554-P2_refused-command-leaves-failure": (1, Y,
        "        try? await persistence.clearRecoveredStoreReadFailure(at: attempt)\n      } else if",
        "      } else if"),
    "554-P3_delayed-read-skips-hook": (1, L,
        "    let prepared = try Self.prepareStore(\n      container: container, lock: lock, metadataBackfillHook: metadataBackfillHook\n",
        "    let prepared = try Self.prepareStore(\n      container: container, lock: lock, metadataBackfillHook: { _ in }\n"),
    "556_snip-check": (2, R, "    try Self.requireUnique(snips.map(\\.id))\n", ""),
    "556_list-check": (2, R, "    try Self.requireUnique(lists.map(\\.id))\n", ""),
    "556_attachment-check": (2, R, "    try Self.requireUnique(attachments.map(\\.id))\n", ""),
    "556_link-id-check": (2, R, "    try Self.requireUnique(references.map(\\.id))\n", ""),
    "556_link-pair-check": (2, R,
        "    try Self.requireUnique(references.map { [$0.snipID, $0.attachmentID] })\n", ""),
    "556_request-check": (2, R, "try Self.requireUnique(requestIDs)", "Set(requestIDs)"),
    "556_order-check": (2, R, "try Dictionary(uniqueStoredRows: metadata)",
        "Dictionary(metadata, uniquingKeysWith: { $1 })"),
    "556_pin-check": (2, R, "try Dictionary(uniqueStoredRows: pinnedAt)",
        "Dictionary(pinnedAt, uniquingKeysWith: { $1 })"),
    "556_done-check": (2, R, "try Dictionary(uniqueStoredRows: doneAt)",
        "Dictionary(doneAt, uniquingKeysWith: { $1 })"),
    "557-2_missing-id-asks-swiftdata": (3, D,
        "      guard value != nil, !(value is NSNull) else { throw SnipLibraryError.invalidStore }\n", ""),
    "557-P4_damage-asks-swiftdata": (3, L,
        "    } catch SnipLibraryError.invalidStore {\n      throw SnipLibraryError.invalidStore\n", ""),
    "557-P2_model-left-open": (3, D,
        "    if let model { _ = NSPersistentStoreCoordinator(managedObjectModel: model) }\n", ""),
    "558-2_unreadable-log-is-empty": (4, C, "errno == ENOENT ? .missing : .unknown", ".missing"),
    "558-P2_coarse-times-accepted": (4, C, "modified[1] % 1_000_000 != 0", "modified[1] >= 0"),
    "558-1_replaced-file-accepted": (4, C,
        "      revision.main.isSameFile(as: openedFile)\n",
        "      revision.main.isSameFile(as: openedFile) || true\n"),
    "558_log-ignored": (4, C,
        "    case .found(let file) where file.hasFineTimes: log = file",
        "    case .found(let file) where file.hasFineTimes: log = nil"),
}

# Building the state repeats the attachment check, so this break needs both gone.
BOTH = [
    ("    try Self.requireUnique(attachments.map(\\.id))\n", ""),
    ("try Dictionary(uniqueStoredRows: attachments.map { ($0.id, $0) })",
     "Dictionary(attachments.map { ($0.id, $0) }, uniquingKeysWith: { $1 })"),
]
action = sys.argv[1]
if action == "list" and sys.argv[2] == "attachments":
    print("556_both-attachment-checks"); sys.exit()
if action == "apply" and sys.argv[2] == "556_both-attachment-checks":
    text = open(R).read()
    for old, new in BOTH:
        assert text.count(old) == 1, old
        text = text.replace(old, new)
    open(R, "w").write(text); sys.exit()
if action == "list":
    print("\n".join(k for k, v in M.items() if v[0] == int(sys.argv[2])))
elif action == "check":
    for name, (layer, path, old, _) in M.items():
        if layer == int(sys.argv[2]):
            text = subprocess.check_output(["git", "show", f"{sys.argv[3]}:{path}"], text=True)
            print("ok" if text.count(old) == 1 else f"MATCHES {text.count(old)}", name)
else:
    _, path, old, new = M[sys.argv[2]]
    text = open(path).read()
    assert text.count(old) == 1, (sys.argv[2], text.count(old))
    open(path, "w").write(text.replace(old, new))
