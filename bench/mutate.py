import sys, pathlib
name, root = sys.argv[1], pathlib.Path(sys.argv[-1])
base = root/"Packages/SnipSnapLibrary/Sources/SnipSnapPersistence"
F, S, X = "ClipboardHistoryFiles.swift", "ClipboardHistoryStore.swift", "ClipboardHistoryFormat.swift"
M = {
 "index-before-content": [(F, "            try rename(staged, to: file)\n            versions[name]", "            if ClipboardFileVersion(of: url) == nil { try rename(staged, to: file) }\n            versions[name]")],
 "no-writer-lock": [(F, "        defer { withExtendedLifetime(lock) {} }\n", "        _ = consume lock\n")],
 "no-reread-when-replaced": [(F, "catch where attempt < 3 && ClipboardFileVersion(of: url) != version {}", "catch where attempt > 3 {}")],
 "no-cleanup-after-failure": [(F, "if !isCommitted { for file in added", "if isCommitted, added.isEmpty { for file in added")],
 "failure-removes-shared-content": [(F, "if ClipboardFileVersion(of: file) == nil { added.append(file) }", "added.append(file)")],
 "no-set-aside-check": [(F, "for name in unused where !needed.contains(name) {", "for name in unused {")],
 "remove-despite-unreadable-set-aside": [(F, "let data = try? contents(of: copy) else { return nil }", "let data = try? contents(of: copy) else { continue }")],
 "undecodable-set-aside-keeps-nothing": [(F, "needed.formUnion(names.filter { !needed.contains($0) && Self.text(data, mentions: $0) })", "_ = Self.text(data, mentions: \"\")")],
 "never-remove-content": [(F, "for name in unused where !needed.contains(name) {", "for name in unused where !needed.contains(name) && name.isEmpty {")],
 "no-cleanup-at-launch": [(F, "guard !removedLeftovers, ", "guard !removedLeftovers, removedLeftovers, ")],
 "forget-dropped-files": [(F, "droppedFiles: current.droppedFiles.filter { !owned.contains($0.relativePath) }", "droppedFiles: current.droppedFiles.filter { _ in owned.contains(\"\") }")],
 "trust-damaged-content": [(F, "guard ClipboardFileName.content(for: data) == name else", "guard !data.isEmpty else")],
 "ignore-content-versions": [(F, "revision.content.allSatisfy({ ClipboardFileVersion(of: location(of: $0.key, in: latest.folder)) == $0.value })", "revision.content.count >= 0")],
 "never-keep-history": [(F, "if let latest, let revision = latest.revision, revision.index == version,", "if let latest, let revision = latest.revision, revision.index == version, revision.content.isEmpty,")],
 "rewrite-all-content": [(F, "content.matches(old), keep(kept) {", "content.matches(old), kept.isEmpty, keep(kept) {")],
 "unlimited-recent-removals": [(F, "recentRemovalLimit = 500", "recentRemovalLimit = 5_000_000")],
 "accept-unknown-format": [(X, "guard format == ClipboardHistoryIndex.currentFormat else", "guard format >= ClipboardHistoryIndex.currentFormat else")],
 "entries-key": [(X, "    var history: [Entry]\n", "    var history: [Entry]\n    var entries: [Entry]? = []\n")],
 "ignore-permissions": [(F, "if let mode { fchmod(descriptor, mode) }", "_ = mode")],
 "replace-unreadable-history": [(S, "            let previous = try storage.current()\n", "            let previous = try? storage.current()\n")],
}
if name == "list": print(" ".join(M)); sys.exit()
if name == "survivors": print("no-reread-when-replaced trust-damaged-content rewrite-all-content accept-unknown-format"); sys.exit()
for file, old, new in M[name]:
    f = base/file; s = f.read_text(); assert s.count(old) == 1, (name, s.count(old)); f.write_text(s.replace(old, new))
