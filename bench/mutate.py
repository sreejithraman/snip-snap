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
 "never-reuse-local": [(T, "if !manifest.entries.isEmpty, fetchedReferences", "if manifest.entries.isEmpty, fetchedReferences")],
 "ignore-download-digest": [(T, "            guard Self.digest(data) == reference.digest else { throw ClipboardCloudError.invalidPayload }\n", "")],
 "never-delay": [(S, "refusedUpload.retryAt > now(), ", "refusedUpload.retryAt > now(), false, ")],
 "delay-new-content": [(S, "refusedUpload.retryAt > now(), refusedUpload.snapshot.hasSameHistory(as: snapshot)", "refusedUpload.retryAt > now()")],
 "delay-dropped-uploads": [(S, " && !CloudKitRetryPolicy.isTransient(error)", "")],
 "delay-conflicts": [(S, "error as? ClipboardCloudError != .conflict && ", "")],
 "delay-cancelled-uploads": [(S, " && !Task.isCancelled && self.isCurrentRun(runID)", " && self.isCurrentRun(runID)")],
 "delay-stopped-uploads": [(S, " && !Task.isCancelled && self.isCurrentRun(runID)", "")],
 "delay-after-user-retry": [(S, "        refusedUpload = nil\n        delaysEnded += 1\n", "")],
 "delay-after-stop": [(S, "        settled = nil\n        refusedUpload = nil\n", "        settled = nil\n")],
 "delay-kept-after-success": [(S, "                    refusedUpload = nil\n", "")],
 "541-1-revision-before-check": [(S, "                let startingRevision = await store.revision\n", ""), (S, "                var settledRevision: ClipboardHistoryRevision?\n", "                let startingRevision = await store.revision\n                var settledRevision: ClipboardHistoryRevision?\n")],
 "545-1-import-only-when-absent": [(S, "!hasUsableFile(file, byteCount: data.count)", "!FileManager.default.fileExists(atPath: files.url(for: file).path)")],
 "545-1-keep-permissions": [("../SnipSnapPersistence/ClipboardFileStore.swift", "guard rename(staged.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }", "try data.write(to: target, options: .atomic)")],
 "545-3-always-write": [("../SnipSnapPersistence/ClipboardFileStore.swift", "        if isReadable, (try? Data(contentsOf: target)) == data { return }\n", "")],
 "545-3-always-stage": [("../SnipSnapPersistence/ClipboardFileStore.swift", "guard !isReadable, FileManager", "guard FileManager")],
 "545-2-remove-first": [("../SnipSnapPersistence/ClipboardFileStore.swift", "        let staged = rootURL", "        try? FileManager.default.removeItem(at: target)\n        let staged = rootURL")],
 "546-1-decoded-before-import": [(S, "decodedCache[id] = nil", "decodedCache[id] = (data, payload)")],
 "545-1-ignore-readability": [(S, "values?.fileSize == byteCount\n            && FileManager.default.isReadableFile(atPath: url.path)", "values?.fileSize == byteCount")],
 "545-1-ignore-size": [(S, "values?.isRegularFile == true && values?.fileSize == byteCount", "values?.isRegularFile == true")],
 "546-1-cache-unchecked-local": [(S, "payloads[entry.id] = try? encode(entry)", "payloads[entry.id] = try? encodedPayload(for: entry)")],
 "547-1-retry-ignored-while-uploading": [(S, "\n                                && delaysEnded == self.delaysEnded", "")],
 "547-P1-forget-only-after-upload": [(S, "                    refusedUpload = nil\n", "                    if uploaded { refusedUpload = nil }\n")],
}
W11 = {
 "forget-stored-payloads": [(T, "references.contains($0.key) || !fetchedReferences.contains($0.key) }\n", "references.contains($0.key) }\n        uploaded = []\n")],
 "skip-vanished-check": [(T, "        if !manifestOutcomeUnknown { try await forgetMissingUploads() }\n", "")],
 "550-1-check-only-smallest": [(T, "uploaded.subtracting(fetchedReferences).map {", "uploaded.subtracting(fetchedReferences).sorted { (cache[$0]?.count ?? .max) < (cache[$1]?.count ?? .max) }.prefix(1).map {")],
 "550-1-one-request-for-all": [(T, "by: Self.recordsPerRequest)", "by: 1_000)"), (T, "start + Self.recordsPerRequest", "start + 1_000")],
 "550-3-retry-without-fetch": [(T, "if !manifestOutcomeUnknown { try", "do { try")],
 "550-6-made-up-conflict": [(T, "        if !manifestOutcomeUnknown { try", "        if manifestOutcomeUnknown { throw ClipboardCloudError.conflict }\n        do { try")],
 "550-5-smaller-cap": [(T, "prefix(Self.recordsPerRequest - 1)", "prefix(200)")],
 "550-5-leftovers-first": [(T, "Array(fetchedReferences.subtracting(published)) + unpublished", "Array(unpublished) + fetchedReferences.subtracting(published)")],
 "550-4-delete-all-at-once": [(T, "prefix(Self.recordsPerRequest - 1)", "prefix(1_000)")],
 "550-4-forget-the-rest": [(T, "published.union(obsolete.dropFirst(deleted.count))", "published")],
 "550-P1-zone-loss-fails": [(T, "where Self.isMissingZone(error) {", "where Self.isMissingZone(error) && false {")],
 "550-P1-ignore-partial-failure": [(T, ".map(isMissingZone) == true", ".map(isMissingZone) == nil")],
 "550-P2-download-to-check": [(T, "try await calls.recordMetadata(ids, .small) }", "var found: [CKRecord.ID: Result<CKRecord, any Error>] = [:]; for id in ids { do { found[id] = .success(try await calls.record(id, .transfer)) } catch let error as CKError where error.code == .unknownItem { found[id] = .failure(error) } }; return found }")],
 "550-P3-other-name-wins": [(T, "fetchedReferences.contains($0) ? $0 : $1", "fetchedReferences.contains($0) ? $1 : $0")],
 "550-2-replace-any-manifest": [(T, "policy: .ifServerRecordUnchanged,", "policy: .allKeys,")],
 "550-2-manifest-not-atomic": [(T, "deleting, policy, true, .transfer", "deleting, policy, false, .transfer")],
 "name-after-upload": [(T, "            cache[recordName] = data\n            references[id]", "            references[id]"), (T, "            uploaded.insert(recordName)\n        }\n        let record: CKRecord", "            cache[recordName] = data; uploaded.insert(recordName)\n        }\n        let record: CKRecord")],
 "keep-abandoned-payloads": [(T, "Array(fetchedReferences.subtracting(published)) + unpublished", "Array(fetchedReferences.subtracting(published)) + unpublished.prefix(0)")],
}
if name == "list": print(" ".join(M)); sys.exit()
if name == "list-w11": print(" ".join(W11)); sys.exit()
M.update(W11)
for file, old, new in M[name]:
    f = base/file; s = f.read_text(); assert s.count(old) == 1, (name, s.count(old)); f.write_text(s.replace(old, new))
