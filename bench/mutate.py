import sys, pathlib
name, root = sys.argv[1], pathlib.Path(sys.argv[2])
f = root/"Packages/SnipSnapLibrary/Sources/SnipSnapCloud/ClipboardCloudSyncService.swift"
s = f.read_text()
M = {
 "never-skip": ("if let settled, settled.revision == startingRevision,", "if let settled, false, settled.revision == startingRevision,"),
 "ignore-file": ("if let settled, settled.revision == startingRevision,", "if let settled,"),
 "ignore-remote": ("settled.remote.hasSameHistory(as: remote) && ", ""),
 "ignore-shared-files": ("settled.sharedFiles.allSatisfy", "[ClipboardOwnedFile]().allSatisfy"),
 "keep-after-stop": ("        pendingEntryIDs = []\n        settled = nil\n", "        pendingEntryIDs = []\n"),
}
old, new = M[name]; assert s.count(old) == 1, (name, s.count(old)); f.write_text(s.replace(old, new))
