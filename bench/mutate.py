import sys, pathlib
name, root = sys.argv[1], pathlib.Path(sys.argv[-1])
base = root/"Packages/SnipSnapLibrary/Sources/SnipSnapCloud"
S, T = "ClipboardCloudSyncService.swift", "ClipboardCloudTransport.swift"
same = "decodedCache[entry.id]?.1.entry == Self.uploadEntry(for: entry) {"
order = "files.sorted(by: { $0.key.uuidString < $1.key.uuidString })"
M = {
 "original-loop": [(S, order, "files"), (S, same, "false, remoteData.isEmpty {")],
 "files-in-dictionary-order": [(S, order, "files")],
 "compare-bytes-only": [(S, same, "false, remoteData.isEmpty {")],
 "never-compare-content": [(S, same, "!remoteData.isEmpty {")],
 "ignore-local-digest": [(T, "guard let data = local[id], Self.digest(data) == reference.digest else", "guard let data = local[id] else")],
 "never-reuse-local": [(T, "if cache.isEmpty, !manifest.entries.isEmpty {", "if cache.isEmpty, manifest.entries.isEmpty {")],
 "ignore-download-digest": [(T, "            guard Self.digest(data) == reference.digest else { throw ClipboardCloudError.invalidPayload }\n", "")],
 "never-delay": [(S, "refusedUpload.retryAt > now(), ", "refusedUpload.retryAt > now(), false, ")],
 "delay-new-content": [(S, "refusedUpload.retryAt > now(), refusedUpload.snapshot.hasSameHistory(as: snapshot)", "refusedUpload.retryAt > now()")],
 "delay-dropped-uploads": [(S, " && !CloudKitRetryPolicy.isTransient(error)", "")],
 "delay-conflicts": [(S, "error as? ClipboardCloudError != .conflict && ", "")],
 "delay-cancelled-uploads": [(S, " && !Task.isCancelled && self.isCurrentRun(runID)", " && self.isCurrentRun(runID)")],
 "delay-stopped-uploads": [(S, " && !Task.isCancelled && self.isCurrentRun(runID)", "")],
 "delay-after-user-retry": [(S, "public func endUploadDelay() { refusedUpload = nil }", "public func endUploadDelay() {}")],
 "delay-after-stop": [(S, "        settled = nil\n        refusedUpload = nil\n", "        settled = nil\n")],
 "delay-kept-after-success": [(S, "                        refusedUpload = nil\n                        uploaded = true\n", "                        uploaded = true\n")],
}
if name == "list": print(" ".join(M)); sys.exit()
for file, old, new in M[name]:
    f = base/file; s = f.read_text(); assert s.count(old) == 1, (name, s.count(old)); f.write_text(s.replace(old, new))
