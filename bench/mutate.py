import sys, pathlib
name, root = sys.argv[1], pathlib.Path(sys.argv[-1])
base = root/"Packages/SnipSnapLibrary/Sources/SnipSnapPersistence"
F, S, X = "ClipboardHistoryFiles.swift", "ClipboardHistoryStore.swift", "ClipboardHistoryFormat.swift"
M = {
 "drop-raw-names": [(F, "fileNames: index.fileNames)", "fileNames: Set(names.map { $0.1 }))")],
 "any-stat-error-is-absence": [(X, "if errno == ENOENT || errno == ENOTDIR { return nil }", "if errno != 0 { return nil }")],
 "replace-shared-file": [(F, "            if let reusable, reusable.fileNames.contains(name), try keep(name) { return name }\n", "")],
 "write-an-empty-history": [(F, "(version == nil ? ClipboardHistoryState() : nil)", "nil")],
 "lock-before-checking": [(S, "if !storage.hasContentFolder {", "if !storage.hasContentFolder, storage.loadCount < 0 {")],
 "copy-pinned-file-twice": [(S, "if let tried, tried.from == state { state = tried.to } else { try change(&state) }", "_ = tried; try change(&state)")],
 "clean-up-before-flushing": [(F, "            try flushHistory()\n            removedLeftovers", "            removedLeftovers")],
 "clean-up-once": [(F, "removedLeftovers = removeUnused(", "removedLeftovers = true; removeUnused(")],
 "reset-without-flush": [(S, "            try storage.flushHistory()\n", "")],
 "compare-text-as-strings": [(X, "plainText.utf8.elementsEqual(entry.plainText.utf8)", "plainText.utf8.count == entry.plainText.utf8.count && plainText == entry.plainText")],
 "any-folder-name": [(X, "!index.folder.isEmpty, !index.folder.hasPrefix(\".\"), !index.folder.contains(\"/\"),\n", "\n")],
 "any-content-name": [(X, "index.fileNames.allSatisfy(ClipboardFileName.isContent)", "index.fileNames.count >= 0")],
 "overwrite-older-build": [(F, "        guard try ClipboardFileVersion(of: url) == previous?.revision?.index ?? version else { throw POSIXError(.EAGAIN) }\n", "")],
 "no-read-back": [(F, "if let previous, previous.folder == nil {", "if let previous, previous.folder == nil, names.count < 0 {")],
 "keep-dropped-files": [(F, "for file in droppedFiles where !needed.contains(file.relativePath) {", "for file in droppedFiles where needed.contains(\"\") {")],
 "keep-stale-older-removals": [(X, "guard older.keys.allSatisfy({ dates[$0] != nil }) else { return nil }\n", "")],
}
if name == "list": print(" ".join(M)); sys.exit()
for file, old, new in M[name]:
    f = base/file; s = f.read_text(); assert s.count(old) == 1, (name, s.count(old)); f.write_text(s.replace(old, new))
