import Foundation
import SnipSnapCore
import SwiftData

extension SwiftDataSnipLibrary {
  var cloudAttachmentFiles: CloudAttachmentCacheFiles {
    CloudAttachmentCacheFiles(
      attachmentRootURL: attachmentRootURL,
      lockURL: lockURL,
      cacheContainerURL: attachmentCacheRootURL
    )
  }

  /// Matches the upload rows to the library's attachments, and returns the library they now match.
  @discardableResult
  package func reconcileCloudAttachments(
    namespaceKey: CloudSyncNamespaceKey,
    metadataZoneName: String,
    metadataOwnerName: String,
    payloadZoneName: String,
    payloadOwnerName: String,
    digestFile: @Sendable (URL) throws -> Data = AttachmentFileIO.digest(at:)
  ) throws -> SnipLibrarySnapshot {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let loaded = try readSaved(container: container)
    let existing = try Self.cloudAttachmentPublications(
      namespaceKey: namespaceKey,
      context: context
    )
    let byAttachment = try Dictionary(uniqueStoredRows: existing.map { ($0.attachmentID, $0) })
    var cleanupQueue = try CloudAttachmentCleanupQueue(
      namespaceKey: namespaceKey,
      context: context
    )
    try lock.check()
    try sweepCloudAttachmentUploads(
      namespaceKey: namespaceKey,
      keeping: Set(existing.compactMap { row in
        row.lifecycle.queuedUploadRelativePath?.split(separator: "/").first.map(String.init)
      })
    )
    var local: [UUID: (UUID, Int, SnipAttachment)] = [:]
    for snip in loaded.state.snips {
      for (position, attachment) in snip.attachments.enumerated() {
        // Two snips share a file until a choice about them is made. Its record stays with the snip it names.
        guard local[attachment.id] == nil || byAttachment[attachment.id]?.snipID == snip.id else { continue }
        local[attachment.id] = (snip.id, position, attachment)
      }
    }

    var changed = false
    var createdUploadFiles: [URL] = []
    var uploadFilesToRemove: [URL] = []
    do {
      for (attachmentID, value) in local.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
        try lock.check()
        let localSourcePath = value.2.relativePath.hasPrefix("CloudDownloads/")
          ? nil : value.2.relativePath
        if let row = byAttachment[attachmentID] {
          if row.lifecycle.restoreLocalPresence() { changed = true }
          if row.snipID != value.0 || row.position != value.1 {
            row.snipID = value.0
            row.position = value.1
            row.lifecycle.editMetadataLocally()
            changed = true
          }
          guard let localSourcePath else {
            if row.fileName != value.2.fileName || row.contentType != value.2.contentType {
              row.fileName = value.2.fileName
              row.contentType = value.2.contentType
              row.lifecycle.editMetadataLocally()
              changed = true
            }
            continue
          }
          let sourceURL = try Self.validatedChild(
            relativePath: localSourcePath,
            root: attachmentRootURL
          )
          let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
          guard values.isRegularFile == true else {
            throw CloudAttachmentStorageError.missingPayload
          }
          let byteCount = Int64(values.fileSize ?? -1)
          try lock.check()
          let digest = try digestFile(sourceURL)
          try lock.check()
          let payloadChanged = row.sha256 != digest || row.byteCount != byteCount
          let metadataChanged = payloadChanged
            || row.fileName != value.2.fileName
            || row.contentType != value.2.contentType
            || row.lifecycle.localSourceRelativePath != localSourcePath
          if payloadChanged {
            if let oldUpload = try row.lifecycle.queuedUploadRelativePath.map({
              try Self.validatedChild(relativePath: $0, root: cloudAttachmentUploadRoot(
                namespaceKey: namespaceKey
              ))
            }) {
              uploadFilesToRemove.append(oldUpload)
            }
            let payloadRecordName = UUID().uuidString.lowercased()
            try lock.check()
            let upload = try stageCloudAttachmentUpload(
              sourceURL: sourceURL,
              namespaceKey: namespaceKey,
              payloadRecordName: payloadRecordName
            )
            createdUploadFiles.append(upload.url)
            if let owedCleanup = row.lifecycle.replacePayload(
              with: CloudTextStorageIdentity(
                zoneName: payloadZoneName,
                ownerName: payloadOwnerName,
                recordName: payloadRecordName
              ),
              queuedUpload: upload.relativePath
            ) {
              cleanupQueue.queue(owedCleanup, blockedBy: row.attachmentID)
            }
          } else if !row.lifecycle.isPayloadAccepted {
            try lock.check()
            let upload = try stageCloudAttachmentUpload(
              sourceURL: sourceURL,
              namespaceKey: namespaceKey,
              payloadRecordName: row.payloadRecordName
            )
            if row.lifecycle.queuedUploadRelativePath == nil {
              createdUploadFiles.append(upload.url)
            }
            if row.lifecycle.restageQueuedUpload(upload.relativePath) { changed = true }
          }
          if metadataChanged {
            row.fileName = value.2.fileName
            row.contentType = value.2.contentType
            row.byteCount = byteCount
            row.sha256 = digest
            row.lifecycle.setLocalSource(localSourcePath)
            row.lifecycle.editMetadataLocally()
            changed = true
          }
          continue
        }
        // A retired generation may leave attachment metadata for bytes this
        // device never downloaded. There is no local file to queue for upload.
        guard let localSourcePath else { continue }
        let sourceURL = try Self.validatedChild(
          relativePath: localSourcePath,
          root: attachmentRootURL
        )
        try lock.check()
        let digest = try digestFile(sourceURL)
        try lock.check()
        let metadataIdentity = CloudTextStorageIdentity(
          zoneName: metadataZoneName,
          ownerName: metadataOwnerName,
          recordName: "a-\(attachmentID.uuidString.lowercased())"
        )
        let payloadRecordName = UUID().uuidString.lowercased()
        let payloadIdentity = CloudTextStorageIdentity(
          zoneName: payloadZoneName,
          ownerName: payloadOwnerName,
          recordName: payloadRecordName
        )
        try lock.check()
        let upload = try stageCloudAttachmentUpload(
          sourceURL: sourceURL,
          namespaceKey: namespaceKey,
          payloadRecordName: payloadRecordName
        )
        createdUploadFiles.append(upload.url)
        let row = StoredCloudAttachmentPublication(
          namespaceKey: namespaceKey,
          attachmentID: attachmentID,
          snipID: value.0,
          position: value.1,
          fileName: value.2.fileName,
          contentType: value.2.contentType,
          byteCount: value.2.byteCount,
          sha256: digest,
          sourceRelativePath: value.2.relativePath,
          metadataIdentity: metadataIdentity,
          payloadIdentity: payloadIdentity
        )
        row.lifecycle = .localAttachment(
          localSource: value.2.relativePath,
          payloadIdentity: payloadIdentity,
          queuedUpload: upload.relativePath
        )
        context.insert(row)
        changed = true
      }

      // A snip restored by a remote edit can wait for its list (ADR 0014). Its attachments stay,
      // so no metadata delete or payload cleanup goes out in that window.
      let awaitingRestore = try Self.cloudSnipsAwaitingRestore(namespaceKey: namespaceKey, context: context)
      for row in existing where local[row.attachmentID] == nil && awaitingRestore.contains(row.snipID)
        && !row.lifecycle.isLocallyPresent && row.lifecycle.hasPublishedMetadata
        && !row.lifecycle.wasRemovedFromKeptSnip
      {
        if row.lifecycle.restoreLocalPresence() { changed = true }
      }
      let unlinked = existing.filter {
        local[$0.attachmentID] == nil && $0.lifecycle.isLocallyPresent
          && !awaitingRestore.contains($0.snipID)
      }
      let knownSnipIDs = unlinked.isEmpty ? [] : try Self.cloudSnipIDs(
        namespaceKey: namespaceKey, context: context
      ).union(loaded.state.snips.map(\.id))
      let keptFileIDs = unlinked.isEmpty ? [] : Set(loaded.rows.attachments.map(\.id))
      for row in unlinked {
        // A peer put this file in a snip this device doesn't have: one deleted here, which the
        // peer recovers with the file, or a merged one that hasn't arrived. Don't delete the file.
        // A file added here keeps its record when a peer moves it, but not when it's removed here.
        if row.lifecycle.isMetadataAccepted, !knownSnipIDs.contains(row.snipID),
          row.lifecycle.localSourceRelativePath == nil || keptFileIDs.contains(row.attachmentID)
        {
          continue
        }
        try lock.check()
        changed = true
        let abandonedUpload: CloudAttachmentAbandonedUpload?
        let snipIsKept = loaded.state.snips.contains { $0.id == row.snipID }
        switch row.lifecycle.removeLocally(fromKeptSnip: snipIsKept) {
        case .awaitMetadataDeletion(let abandoned):
          abandonedUpload = abandoned
        case .discard(let abandoned):
          abandonedUpload = abandoned
          context.delete(row)
        }
        if let abandonedUpload {
          cleanupQueue.queue(abandonedUpload.cleanup)
          if let upload = try abandonedUpload.queuedUpload.map({
            try Self.validatedChild(
              relativePath: $0,
              root: cloudAttachmentUploadRoot(namespaceKey: namespaceKey)
            )
          }) {
            uploadFilesToRemove.append(upload)
          }
        }
      }
      try lock.check()
      if changed {
        try afterMutationBeforeSave()
        try lock.check()
        try save(context)
      }
      for url in uploadFilesToRemove {
        // The transaction committed; leave remaining cleanup for the next sweep.
        if (try? lock.check()) == nil { break }
        CloudAttachmentCacheFiles.remove(url, includingParentDirectory: true)
      }
    } catch {
      context.rollback()
      for url in createdUploadFiles {
        CloudAttachmentCacheFiles.remove(url, includingParentDirectory: true)
      }
      throw error
    }
    lastKnownState = loaded.state
    seenRequestIDs = loaded.state.seenRequestIDs
    rememberAttachments(in: loaded.state)
    return makeSnapshot(state: loaded.state, sortedBy: .manual)
  }

  package func cloudAttachmentStorageSnapshot(
    namespaceKey: CloudSyncNamespaceKey
  ) throws -> CloudAttachmentStorageSnapshot {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try libraryContext(container: container, reading: [
      StoredCloudAttachmentPublication.self, StoredCloudAttachmentCleanup.self,
      StoredCloudAttachmentCacheEntry.self,
    ])
    let uploadRoot = try cloudAttachmentUploadRoot(namespaceKey: namespaceKey)
    let publications = try Self.cloudAttachmentPublications(
      namespaceKey: namespaceKey,
      context: context
    )
      .map { row in
        let lifecycle = row.lifecycle
        return CloudAttachmentPublication(
          metadata: row.metadata,
          metadataIdentity: row.metadataIdentity,
          isLocallyPresent: lifecycle.isLocallyPresent,
          localSourceURL: try lifecycle.localSourceRelativePath.map {
            try Self.validatedChild(relativePath: $0, root: attachmentRootURL)
          },
          sourceURL: try lifecycle.queuedUploadRelativePath.map {
            try Self.validatedChild(relativePath: $0, root: uploadRoot)
          },
          payloadAccepted: lifecycle.isPayloadAccepted,
          payloadShadowData: lifecycle.payloadShadowData,
          metadataAccepted: lifecycle.isMetadataAccepted,
          metadataShadowData: lifecycle.metadataShadowData,
          priorPayloadIdentity: lifecycle.replacedPayload?.identity,
          priorPayloadShadowData: lifecycle.replacedPayload?.shadowData,
          lastFailure: lifecycle.lastFailure,
          revision: lifecycle.revision
        )
      }
      .sorted { $0.metadata.attachmentID.uuidString < $1.metadata.attachmentID.uuidString }
    let cleanups = try Self.cloudAttachmentCleanups(
      namespaceKey: namespaceKey,
      context: context
    )
      .map {
        CloudAttachmentCleanup(
          identity: $0.identity,
          shadowData: $0.shadowData,
          blockedByAttachmentID: $0.blockedByAttachmentID,
          lastFailure: $0.lastFailure.flatMap(CloudAttachmentFailure.init(rawValue:)),
          revision: $0.revision
        )
      }
      .sorted { $0.identity.key < $1.identity.key }
    let caches = try Self.cloudAttachmentCacheEntries(
      namespaceKey: namespaceKey,
      context: context
    )
      .map {
        CloudAttachmentCacheEntry(
          attachmentID: $0.attachmentID,
          payloadIdentity: $0.payloadIdentity,
          fileURL: try cloudAttachmentFiles.cacheFileURL(
            relativePath: $0.relativePath,
            namespaceKey: namespaceKey
          ),
          byteCount: $0.byteCount,
          lastAccessedAt: $0.lastAccessedAt
        )
      }
      .sorted { $0.attachmentID.uuidString < $1.attachmentID.uuidString }
    return CloudAttachmentStorageSnapshot(
      publications: publications,
      cleanups: cleanups,
      cacheEntries: caches
    )
  }

  package func quarantineCloudAttachmentOperations(
    namespaceKey: CloudSyncNamespaceKey,
    publicationIDs: Set<UUID>,
    cleanupIdentities: Set<CloudTextStorageIdentity>
  ) throws {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    guard !publicationIDs.isEmpty || !cleanupIdentities.isEmpty else { return }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let publications = try Self.cloudAttachmentPublications(
      namespaceKey: namespaceKey,
      context: context
    )
    let cleanups = try Self.cloudAttachmentCleanups(
      namespaceKey: namespaceKey,
      context: context
    )
    var changed = false
    for row in publications where publicationIDs.contains(row.attachmentID) {
      if row.lifecycle.quarantine() { changed = true }
    }
    for row in cleanups where cleanupIdentities.contains(row.identity) {
      if row.quarantine() { changed = true }
    }
    if changed {
      try afterMutationBeforeSave()
      try lock.check()
      try save(context)
    }
  }

  package func clearManuallyRetryableCloudAttachmentFailures(
    namespaceKey: CloudSyncNamespaceKey
  ) throws {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let publications = try Self.cloudAttachmentPublications(
      namespaceKey: namespaceKey,
      context: context
    )
    let cleanups = try Self.cloudAttachmentCleanups(
      namespaceKey: namespaceKey,
      context: context
    )
    var changed = false
    for row in publications {
      if row.lifecycle.clearManuallyRetryableFailure() { changed = true }
    }
    for row in cleanups {
      if row.clearManuallyRetryableFailure() { changed = true }
    }
    if changed {
      try afterMutationBeforeSave()
      try lock.check()
      try save(context)
    }
  }

  package func cloudAttachmentStagingRoot(namespaceKey: CloudSyncNamespaceKey) throws -> URL {
    try cloudAttachmentFiles.stagingRoot(namespaceKey: namespaceKey.rawValue)
  }

  /// Validates a transport receipt and its staged bytes, installs the file, commits the
  /// matching cache row, rolls back an uncommitted install, and discards safe staging leaves.
  package func installCloudAttachmentDownload(
    namespaceKey: CloudSyncNamespaceKey,
    attachmentID: UUID,
    expectedPayloadIdentity: CloudTextStorageIdentity,
    expectedField: String,
    download: CloudAttachmentCacheDownload,
    maximumBytes: Int64,
    now: Date,
    afterSave: @Sendable () -> Void = {}
  ) throws -> URL {
    let namespaceKey = namespaceKey.rawValue
    defer {
      cloudAttachmentFiles.discardStagedFileIfSafe(
        download.fileURL,
        namespaceKey: namespaceKey
      )
    }
    guard maximumBytes >= 0, let container else { throw SnipLibraryError.storeUnavailable }
    guard download.payloadIdentity == expectedPayloadIdentity,
      download.field == expectedField
    else { throw CloudAttachmentStorageError.invalidMetadata }
    let lock = try SnipStoreFileLock(url: lockURL)
    var step = CloudAttachmentCacheInstallStep.validating
    defer { finishCloudAttachmentCacheInstall(step, lock: lock) }
    let context = try libraryContext(container: container, reading: [
      StoredCloudAttachmentPublication.self, StoredCloudAttachmentCacheEntry.self,
      StoredAttachmentRecord.self,
    ])
    var filesToRemoveAfterCommit: [URL] = []
    guard let publication = try Self.cloudAttachmentPublications(
      namespaceKey: namespaceKey,
      context: context
    ).first(where: { $0.attachmentID == attachmentID })
    else { throw CloudAttachmentStorageError.missingPublication }
    guard publication.payloadIdentity == expectedPayloadIdentity,
      publication.byteCount == download.byteCount,
      publication.sha256 == download.sha256
    else {
      if publication.payloadIdentity != expectedPayloadIdentity {
        throw CloudAttachmentStorageError.staleTransition
      }
      throw CloudAttachmentStorageError.invalidMetadata
    }
    guard publication.byteCount <= maximumBytes else {
      throw CloudAttachmentStorageError.sizeMismatch
    }
    try cloudAttachmentFiles.validateStagedFile(
      download.fileURL,
      namespaceKey: namespaceKey,
      expectedByteCount: publication.byteCount,
      expectedSHA256: publication.sha256
    )
    let relativePath = CloudAttachmentCacheFiles.cacheEntryRelativePath(
      attachmentID: attachmentID,
      fileName: publication.fileName
    )
    let destination = try cloudAttachmentFiles.installStagedFile(
      download.fileURL,
      namespaceKey: namespaceKey,
      relativePath: relativePath
    )
    step = .moved(destination: destination)
    let key = StoredCloudAttachmentCacheEntry.key(
      namespaceKey: namespaceKey,
      attachmentID: attachmentID
    )
    for old in try Self.cloudAttachmentCacheEntries(
      namespaceKey: namespaceKey,
      context: context
    ) where old.id == key {
      if let oldURL = try? cloudAttachmentFiles.cacheFileURL(
        relativePath: old.relativePath,
        namespaceKey: namespaceKey
      ) {
        filesToRemoveAfterCommit.append(oldURL)
      }
      context.delete(old)
    }
    context.insert(StoredCloudAttachmentCacheEntry(
      namespaceKey: namespaceKey,
      attachmentID: attachmentID,
      payloadIdentity: publication.payloadIdentity,
      relativePath: relativePath,
      byteCount: publication.byteCount,
      lastAccessedAt: now
    ))
    let domainRelativePath = "CloudDownloads/"
      + CloudAttachmentCacheFiles.namespaceDigest(namespaceKey) + "/" + relativePath
    if let attachment = try Self.storedAttachments(
      attachmentID: attachmentID,
      context: context
    ).first
    {
      attachment.relativePath = domainRelativePath
      attachment.contentType = publication.contentType
      attachment.byteCount = publication.byteCount
    }
    let entries = try Self.cloudAttachmentCacheEntries(
      namespaceKey: namespaceKey,
      context: context
    )
      .sorted {
        if $0.lastAccessedAt != $1.lastAccessedAt { return $0.lastAccessedAt < $1.lastAccessedAt }
        return $0.id < $1.id
      }
    var total = entries.reduce(Int64(0)) { $0 + $1.byteCount }
    for entry in entries where total > maximumBytes && entry.attachmentID != attachmentID {
      let url = try cloudAttachmentFiles.cacheFileURL(
        relativePath: entry.relativePath,
        namespaceKey: namespaceKey
      )
      filesToRemoveAfterCommit.append(url)
      total -= entry.byteCount
      context.delete(entry)
    }
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
    step = .committed(destination: destination, supersededFiles: filesToRemoveAfterCommit)
    afterSave()
    return destination
  }

  private func finishCloudAttachmentCacheInstall(
    _ step: CloudAttachmentCacheInstallStep,
    lock: SnipStoreFileLock
  ) {
    switch step {
    case .validating:
      break
    case .moved(let destination):
      CloudAttachmentCacheFiles.remove(destination)
    case .committed(let destination, let supersededFiles):
      for url in supersededFiles where url != destination {
        // The transaction committed; leave remaining cleanup for the next sweep.
        if (try? lock.check()) == nil { break }
        CloudAttachmentCacheFiles.remove(url)
      }
    }
  }

  package func clearCloudAttachmentCache(namespaceKey: CloudSyncNamespaceKey) throws {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    try cloudAttachmentFiles.clearCacheDirectories(namespaceKey: namespaceKey)
    for entry in try Self.cloudAttachmentCacheEntries(
      namespaceKey: namespaceKey,
      context: context
    ) { context.delete(entry) }
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  /// Repairs crashes between a cache file move, the matching database save, and old-file cleanup.
  package func sweepCloudAttachmentCache(
    namespaceKey: CloudSyncNamespaceKey,
    maximumBytes: Int64
  ) throws {
    let namespaceKey = namespaceKey.rawValue
    guard maximumBytes >= 0, let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let publications = try Dictionary(uniqueStoredRows:
      try Self.cloudAttachmentPublications(namespaceKey: namespaceKey, context: context)
        .map { ($0.attachmentID, $0) }
    )
    let entries = try Self.cloudAttachmentCacheEntries(
      namespaceKey: namespaceKey,
      context: context
    )
      .sorted {
        if $0.lastAccessedAt != $1.lastAccessedAt { return $0.lastAccessedAt < $1.lastAccessedAt }
        return $0.id < $1.id
      }
    var kept: [(StoredCloudAttachmentCacheEntry, URL)] = []
    var filesToRemove: [URL] = []
    var removedEntryIDs: Set<String> = []
    for entry in entries {
      try lock.check()
      guard let publication = publications[entry.attachmentID],
        publication.lifecycle.isPayloadRecoverableFromCloudKit,
        publication.payloadIdentity == entry.payloadIdentity
      else {
        context.delete(entry)
        removedEntryIDs.insert(entry.id)
        continue
      }
      guard let url = try cloudAttachmentFiles.verifiedCacheFileURL(
          relativePath: entry.relativePath,
          namespaceKey: namespaceKey,
          expectedByteCount: publication.byteCount,
          expectedSHA256: publication.sha256,
          migrateLegacy: true
        )
      else {
        context.delete(entry)
        removedEntryIDs.insert(entry.id)
        continue
      }
      kept.append((entry, url))
    }
    var total = kept.reduce(Int64(0)) { $0 + $1.0.byteCount }
    for (entry, url) in kept where total > maximumBytes {
      try lock.check()
      total -= entry.byteCount
      context.delete(entry)
      removedEntryIDs.insert(entry.id)
      filesToRemove.append(url)
    }
    let remainingPaths = Set(kept.compactMap { entry, url in
      removedEntryIDs.contains(entry.id) ? nil : url.standardizedFileURL.path
    })
    if !removedEntryIDs.isEmpty {
      try afterMutationBeforeSave()
      try lock.check()
      try save(context)
    }
    for url in filesToRemove {
      try lock.check()
      CloudAttachmentCacheFiles.remove(url)
    }
    try lock.check()
    try cloudAttachmentFiles.removeCacheOrphans(
      namespaceKey: namespaceKey,
      keeping: remainingPaths
    )
    try lock.check()
    try cloudAttachmentFiles.clearStaging(namespaceKey: namespaceKey)
  }

  package func touchCloudAttachmentCache(
    namespaceKey: CloudSyncNamespaceKey,
    attachmentID: UUID,
    now: Date
  ) throws -> URL? {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try libraryContext(container: container, reading: [
      StoredCloudAttachmentPublication.self, StoredCloudAttachmentCacheEntry.self,
    ])
    guard let row = try Self.cloudAttachmentCacheEntries(
      namespaceKey: namespaceKey,
      context: context
    ).first(where: { $0.attachmentID == attachmentID })
    else { return nil }
    guard let publication = try Self.cloudAttachmentPublications(
      namespaceKey: namespaceKey,
      context: context
    ).first(where: { $0.attachmentID == attachmentID }),
      publication.lifecycle.isPayloadRecoverableFromCloudKit,
      publication.payloadIdentity == row.payloadIdentity
    else {
      if let url = try? cloudAttachmentFiles.cacheFileURL(
        relativePath: row.relativePath,
        namespaceKey: namespaceKey
      ) {
        CloudAttachmentCacheFiles.remove(url, includingParentDirectory: true)
      }
      context.delete(row)
      try lock.check()
      try save(context)
      return nil
    }
    guard let url = try cloudAttachmentFiles.verifiedCacheFileURL(
      relativePath: row.relativePath,
      namespaceKey: namespaceKey,
      expectedByteCount: publication.byteCount,
      expectedSHA256: publication.sha256,
      migrateLegacy: false
    )
    else {
      context.delete(row)
      try lock.check()
      try save(context)
      return nil
    }
    row.lastAccessedAt = now
    try lock.check()
    try save(context)
    return url
  }

  func cloudAttachmentCacheFileURL(
    relativePath: String,
    namespaceKey: String
  ) throws -> URL {
    try cloudAttachmentFiles.cacheFileURL(
      relativePath: relativePath,
      namespaceKey: namespaceKey
    )
  }

  func cloudAttachmentUploadRoot(namespaceKey: String) throws -> URL {
    try cloudAttachmentFiles.uploadRoot(namespaceKey: namespaceKey)
  }

  private func stageCloudAttachmentUpload(
    sourceURL: URL,
    namespaceKey: String,
    payloadRecordName: String
  ) throws -> (relativePath: String, url: URL) {
    try cloudAttachmentFiles.stageUpload(
      sourceURL: sourceURL,
      namespaceKey: namespaceKey,
      payloadRecordName: payloadRecordName
    )
  }

  private func sweepCloudAttachmentUploads(
    namespaceKey: String,
    keeping recordNames: Set<String>
  ) throws {
    try cloudAttachmentFiles.sweepUploads(
      namespaceKey: namespaceKey,
      keeping: recordNames
    )
  }

  private static func cloudSnipIDs(namespaceKey: String, context: ModelContext) throws -> Set<UUID> {
    let key = namespaceKey
    let snip = CloudEntityKind.snip.rawValue
    return Set(try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudEntityRecord> { $0.namespaceKey == key && $0.kind == snip }
    )).map(\.domainID))
  }

  /// Snips with no local row whose accepted record waits for its list to insert them.
  static func cloudSnipsAwaitingRestore(namespaceKey: String, context: ModelContext) throws -> Set<UUID> {
    let key = namespaceKey
    let snip = CloudEntityKind.snip.rawValue
    return Set(try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudEntityRecord> {
        $0.namespaceKey == key && $0.kind == snip && $0.isDeferred
      }
    )).compactMap { record -> UUID? in
      guard let data = record.deferredMutationData,
        let deferred = try? JSONDecoder().decode(CloudDeferredLocalMutation.self, from: data),
        deferred.precondition == .requireMissing,
        case .upsertSnip = deferred.mutation
      else { return nil }
      return record.domainID
    })
  }

  static func cloudAttachmentPublications(
    namespaceKey: String,
    context: ModelContext
  ) throws -> [StoredCloudAttachmentPublication] {
    let key = namespaceKey
    return try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudAttachmentPublication> { $0.namespaceKey == key }
    ))
  }

  static func cloudAttachmentCleanups(
    namespaceKey: String,
    context: ModelContext
  ) throws -> [StoredCloudAttachmentCleanup] {
    let key = namespaceKey
    return try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudAttachmentCleanup> { $0.namespaceKey == key }
    ))
  }

  static func cloudAttachmentCacheEntries(
    namespaceKey: String,
    context: ModelContext
  ) throws -> [StoredCloudAttachmentCacheEntry] {
    let key = namespaceKey
    return try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudAttachmentCacheEntry> { $0.namespaceKey == key }
    ))
  }

  private static func storedAttachments(
    attachmentID: UUID,
    context: ModelContext
  ) throws -> [StoredAttachmentRecord] {
    let id = attachmentID
    return try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredAttachmentRecord> { $0.id == id }
    ))
  }

  static func validatedChild(relativePath: String, root: URL) throws -> URL {
    try CloudAttachmentCacheFiles.validatedChild(relativePath: relativePath, root: root)
  }
}

extension StoredCloudAttachmentPublication {
  var metadataIdentity: CloudTextStorageIdentity {
    CloudTextStorageIdentity(
      zoneName: metadataZoneName,
      ownerName: metadataOwnerName,
      recordName: metadataRecordName
    )
  }

  var metadata: CloudAttachmentMetadataValue {
    CloudAttachmentMetadataValue(
      attachmentID: attachmentID,
      snipID: snipID,
      position: position,
      fileName: fileName,
      contentType: contentType,
      byteCount: byteCount,
      sha256: sha256,
      payloadIdentity: payloadIdentity
    )
  }
}

/// Where a cache install stands when it exits.
private enum CloudAttachmentCacheInstallStep {
  case validating
  /// The file sits at its cache destination, but no saved row names it yet.
  case moved(destination: URL)
  case committed(destination: URL, supersededFiles: [URL])
}
