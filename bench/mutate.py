import sys, pathlib
name, root = sys.argv[1], pathlib.Path(sys.argv[-1])
base = root/"Packages/SnipSnapLibrary/Sources/SnipSnapPersistence"
F, S, X = "ClipboardHistoryFiles.swift", "ClipboardHistoryStore.swift", "ClipboardHistoryFormat.swift"
M = {
 "reset-skips-the-lock": [(S, "        try storage.whileOnlyWriter {\n            try storage.copyAside()", "        guard FileManager.default.fileExists(atPath: url.path) else { return }\n        try storage.whileOnlyWriter {\n            try storage.copyAside()")],
 "change-before-the-lock": [(S, "        return try storage.whileOnlyWriter {\n            let previous = try storage.current()\n", "        var tried: (from: ClipboardHistoryState, to: ClipboardHistoryState)?\n        if !FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(\"clipboard-content\").path) {\n            let stored = try storage.current()?.state ?? ClipboardHistoryState()\n            var state = stored\n            try change(&state)\n            tried = (stored, state)\n        }\n        return try storage.whileOnlyWriter {\n            let previous = try storage.current()\n"), (S, "            try change(&state)\n            try storage.commit", "            if let tried, tried.from == state { state = tried.to } else { try change(&state) }\n            try storage.commit")],
 "exact-folder-name": [(F, "removeUnused(keeping: current.fileNames)", "removeUnused(keeping: current.folder == contentURL.lastPathComponent ? current.fileNames : [])")],
 "overwrite-a-first-older-history": [(F, "        guard previous != nil || version == nil || evenIfUnreadable else { throw POSIXError(.EAGAIN) }\n", "")],
 "no-full-flush": [(F, "return (try? onStep(.fullFlush)) != nil && fcntl(descriptor, F_FULLFSYNC) == 0", "return false")],
 "revision-ignores-the-index": [(X, "    let index: ClipboardFileVersion\n    let content: [String: ClipboardFileVersion]\n", "    let index: ClipboardFileVersion\n    let content: [String: ClipboardFileVersion]\n    package static func == (a: Self, b: Self) -> Bool { a.content == b.content }\n")],
 "drop-raw-names": [(F, "fileNames: index.fileNames)", "fileNames: Set(names.map { $0.1 }))")],
 "any-stat-error-is-absence": [(X, "if errno == ENOENT || errno == ENOTDIR { return nil }", "if errno != 0 { return nil }")],
 "replace-shared-file": [(F, "            if let reusable, reusable.fileNames.contains(name), try keep(name) { return name }\n", "")],
 "write-an-empty-history": [(F, "(version == nil ? ClipboardHistoryState() : nil)", "nil")],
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
