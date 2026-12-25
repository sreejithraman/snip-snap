import sys, pathlib
name, root = sys.argv[1], pathlib.Path(sys.argv[2])
f = root/"Packages/SnipSnapLibrary/Sources/SnipSnapCloud/ClipboardCloudSyncService.swift"
s = f.read_text()
M = {
 "never-skip": ("if let settledRevision, settledRevision == startingRevision {", "if let settledRevision, settledRevision == startingRevision, startingRevision == nil {"),
 "ignore-file": ("if let settledRevision, settledRevision == startingRevision {", "if settledRevision != nil {"),
 "ignore-remote": ("settled.remote.hasSameHistory(as: remote) && ", ""),
 "ignore-shared-files": ("settled.sharedFiles.allSatisfy", "[ClipboardOwnedFile]().allSatisfy"),
 "keep-after-stop": ("        pendingEntryIDs = []\n        settled = nil\n", "        pendingEntryIDs = []\n"),
}
M["revision-before-check"] = ("                var settledRevision: ClipboardHistoryRevision?\n", "                let startingRevision = await store.revision\n                var settledRevision: ClipboardHistoryRevision?\n")
if name == "revision-before-check": s = s.replace("                let startingRevision = await store.revision\n", "", 1)
old, new = M[name]; assert s.count(old) == 1, (name, s.count(old)); f.write_text(s.replace(old, new))
