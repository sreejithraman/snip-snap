import Foundation
import SnipSnapCore
import SwiftData

private struct StoredSnipRecoveryReview: Codable, Equatable, Sendable {
  let storageVersion: Int
  let conflictKey: String
  let recovery: SnipRecoveryRecord

  init(conflictKey: String, recovery: SnipRecoveryRecord) {
    storageVersion = 1
    self.conflictKey = conflictKey
    self.recovery = recovery
  }
}

extension SwiftDataSnipLibrary {
  static let recoveryReviewPrefix = "review-recovery-"

  static func insertRecoveryReviewIfNeeded(
    _ recovery: SnipRecoveryRecord,
    conflictKey: String,
    rows: CloudFullBatchRows
  ) throws {
    try validate(recovery)
    let eventKey = recoveryEventKey(recovery.id)
    let payload = try recoveryReviewData(
      StoredSnipRecoveryReview(conflictKey: conflictKey, recovery: recovery)
    )
    let stored = try rows.recoveryEvents.all(eventKey)
    guard stored.isEmpty else {
      guard stored.allSatisfy({ $0.payload == payload }) else { throw CloudFullStorageError.invalidConflictReplay }
      return
    }
    rows.recoveryEvents.insert(
      StoredCloudRecoveryEvent(
        namespaceKey: rows.namespaceKey,
        eventKey: eventKey,
        payload: payload
      )
    )
  }

  static func updateRecoveryAttachmentPaths(
    events: [StoredCloudRecoveryEvent], context: ModelContext
  ) throws {
    let paths = try Dictionary(uniqueStoredRows:
      try context.fetch(FetchDescriptor<StoredAttachmentRecord>()).map { ($0.id, $0.relativePath) })
    try updateRecoveryAttachments(events: events) { attachment in
      guard let path = paths[attachment.id] else { return }
      attachment.relativePath = path
    }
  }

  static func updateRecoveryAttachments(
    events: [StoredCloudRecoveryEvent], change: (inout SnipAttachment) -> Void
  ) throws {
    for event in events where event.eventKey.hasPrefix(recoveryReviewPrefix) {
      let review = try recoveryReview(from: event)
      guard case .snip(let item) = review.recovery else { continue }
      var snip = item.recovered
      for index in snip.attachments.indices {
        change(&snip.attachments[index])
      }
      guard snip != item.recovered else { continue }
      let updated = RecoveredSnip(id: item.id, currentSnipID: item.currentSnipID,
        recovered: snip, conflictingFields: item.conflictingFields, state: item.state)
      event.payload = try recoveryReviewData(
        StoredSnipRecoveryReview(conflictKey: review.conflictKey, recovery: .snip(updated)))
    }
  }

  /// Recovery choices contain local edits that may exist nowhere in the snip
  /// table. Carry them into the fresh collection with the kept library.
  func copyRecoveryReviews(
    from source: CloudSyncNamespaceKey, to candidate: SwiftDataSnipLibrary,
    namespaceKey: CloudSyncNamespaceKey
  ) async throws {
    let (reviews, conflicts) = try recoveryReviewTransfer(namespaceKey: source.rawValue)
    try await candidate.importRecoveryReviews(
      reviews, conflicts: conflicts, attachmentsAt: attachmentRootURL, namespaceKey: namespaceKey.rawValue)
  }

  private func recoveryReviewTransfer(
    namespaceKey: String
  ) throws -> ([StoredSnipRecoveryReview], [CloudConflictInput]) {
    guard let container, isAvailable else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try libraryContext(container: container)
    let reviews = try Self.recoveryReviews(namespaceKey: namespaceKey, context: context)
    let keys = Set(reviews.map(\.conflictKey))
    let keysByID = Dictionary(uniqueKeysWithValues: keys.map {
      (StoredCloudFullConflict.key(namespaceKey: namespaceKey, conflictKey: $0), $0)
    })
    let conflicts = try context.fetch(FetchDescriptor<StoredCloudFullConflict>())
      .compactMap { row -> CloudConflictInput? in
        guard let key = keysByID[row.id] else { return nil }
        guard let kind = CloudEntityKind(rawValue: row.kind),
          let format = CloudConflictFormat(rawValue: row.format)
        else { throw SnipLibraryError.invalidStore }
        return CloudConflictInput(key: key,
          reference: CloudEntityReference(kind: kind, domainID: row.domainID),
          format: format, payload: row.payload)
      }
    return (reviews, conflicts)
  }

  private func importRecoveryReviews(
    _ reviews: [StoredSnipRecoveryReview], conflicts: [CloudConflictInput], attachmentsAt sourceRoot: URL,
    namespaceKey: String
  ) throws {
    guard !reviews.isEmpty else { return }
    guard let container, isAvailable else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    try copyFiles(ofPending: reviews, from: sourceRoot, context: context)
    let rows = CloudFullBatchRows(context: context, namespaceKey: namespaceKey)
    for conflict in conflicts {
      try Self.insertConflictIfNeeded(conflict, rows: rows)
    }
    for review in reviews {
      try Self.insertRecoveryReviewIfNeeded(review.recovery, conflictKey: review.conflictKey, rows: rows)
    }
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  /// A pending review can hold the only use of a file, which the library transfer then leaves behind.
  /// Keeping both versions uses whatever file this library has for the same attachment, so a
  /// different one stops the change.
  private func copyFiles(
    ofPending reviews: [StoredSnipRecoveryReview], from sourceRoot: URL, context: ModelContext
  ) throws {
    // Without the folder there is nothing to copy, and the path checks below would throw.
    guard FileManager.default.fileExists(atPath: sourceRoot.path) else { return }
    let storedPaths = Dictionary(
      try context.fetch(FetchDescriptor<StoredAttachmentRecord>()).map { ($0.id, $0.relativePath) },
      uniquingKeysWith: { first, _ in first })
    for review in reviews {
      guard case .snip(let item) = review.recovery, item.state == .pending else { continue }
      for attachment in item.recovered.attachments
      where !attachment.relativePath.hasPrefix("CloudDownloads/") {
        let source = try CloudAttachmentCacheFiles.validatedChild(
          relativePath: attachment.relativePath, root: sourceRoot)
        guard FileManager.default.fileExists(atPath: source.path) else { continue }
        try DurableFile.createDirectory(attachmentRootURL)
        let destination = try attachmentURL(relativePath: attachment.relativePath)
        let stored = try storedPaths[attachment.id].map { try attachmentURL(relativePath: $0) }
        for existing in [destination, stored].compactMap({ $0 })
        where FileManager.default.fileExists(atPath: existing.path) {
          guard try AttachmentFileIO.digest(at: existing) == AttachmentFileIO.digest(at: source) else {
            throw SnipLibraryError.transferConflict(.attachmentIdentity(attachment.id))
          }
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else { continue }
        let directory = destination.deletingLastPathComponent()
        try DurableFile.createDirectory(directory)
        _ = try AttachmentFileIO.copyRegularFile(
          from: source, to: destination, expectedByteCount: attachment.byteCount)
        try DurableFile.syncFile(destination)
        try DurableFile.syncDirectory(directory)
      }
    }
  }

  /// Whether a conflict has no recovery review for the user to settle it with. Settling removes both
  /// in one save, so they are read together.
  package func hasConflictWithoutReview(namespaceKey: CloudSyncNamespaceKey) throws -> Bool {
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let reviewed = Set(try Self.recoveryReviews(namespaceKey: namespaceKey.rawValue, context: context)
      .map { StoredCloudFullConflict.key(namespaceKey: namespaceKey.rawValue, conflictKey: $0.conflictKey) })
    return try context.fetch(FetchDescriptor<StoredCloudFullConflict>())
      .contains { $0.namespaceKey == namespaceKey.rawValue && !reviewed.contains($0.id) }
  }

  public func recoverySnapshot(in scope: SnipRecoveryScope) async throws -> SnipRecoverySnapshot {
    guard let container, isAvailable else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    // Snips are shown with this, so damage in other tables must not stop it.
    let context = Self.makeContext(container: container)
    let reviews = try Self.recoveryReviews(namespaceKey: scope.rawValue, context: context)
      .map(\.recovery)
    let snips = reviews.compactMap { review -> RecoveredSnip? in
      guard case .snip(let item) = review else { return nil }
      return item
    }
    let lists = reviews.compactMap { review -> RecoveredListEdit? in
      guard case .list(let item) = review else { return nil }
      return item
    }
    let pendingSnipIDs = Set(snips.filter { $0.state == .pending }.map(\.currentSnipID))
    let waiting = try Self.waitingChanges(
      snipIDs: pendingSnipIDs, namespaceKey: scope.rawValue, skipsDamage: true, context: context)
    // SwiftData would crash on a snip without an ID. Opening the library reports that damage.
    let current = waiting.isEmpty ? [] : (try? readSaved(container: container))?.state.snips ?? []
    return SnipRecoverySnapshot(
      pendingSnips: snips.filter { $0.state == .pending }.sorted {
        $0.id.uuidString < $1.id.uuidString
      },
      promotedSnips: snips.filter { $0.state == .promoted }.sorted {
        $0.id.uuidString < $1.id.uuidString
      },
      pendingLists: lists.sorted { $0.id.uuidString < $1.id.uuidString },
      waitingSnips: current.compactMap { snip in waiting[snip.id]?.applied(to: snip) }.sorted {
        $0.id.uuidString < $1.id.uuidString
      }
    )
  }

  @discardableResult
  public func resolveRecovery(
    _ id: UUID,
    in scope: SnipRecoveryScope,
    choice: SnipRecoveryChoice
  ) async throws -> SnipLibrarySnapshot {
    try await resolveRecovery(id, in: scope, choice: choice, expectation: nil)
  }

  @discardableResult
  public func resolveRecovery(
    _ id: UUID,
    in scope: SnipRecoveryScope,
    choice: SnipRecoveryChoice,
    expectation: SnipRecoveryExpectation?
  ) async throws -> SnipLibrarySnapshot {
    guard let container, isAvailable else { throw SnipLibraryError.storeUnavailable }
    var createdFolders: [URL] = []
    do {
      let lock = try SnipStoreFileLock(url: lockURL)
      defer { withExtendedLifetime(lock) {} }
      // Turning sync off waits for this choice, so damage elsewhere in the sync tables can't stop it.
      let context = try libraryContext(container: container)
      let events = try context.fetch(FetchDescriptor<StoredCloudRecoveryEvent>()).filter {
        $0.namespaceKey == scope.rawValue && $0.eventKey == Self.recoveryEventKey(id)
      }
      guard let event = events.first else { throw SnipLibraryError.recoveryNotFound }
      guard events.allSatisfy({ $0.payload == event.payload }) else { throw SnipLibraryError.invalidStore }
      let review = try Self.recoveryReview(from: event)
      guard review.recovery.id == id else { throw SnipLibraryError.recoveryChanged }
      let conflictID = StoredCloudFullConflict.key(
        namespaceKey: scope.rawValue,
        conflictKey: review.conflictKey
      )
      let conflicts = try context.fetch(FetchDescriptor<StoredCloudFullConflict>())
        .filter { $0.id == conflictID }
      guard let conflict = conflicts.first else { throw SnipLibraryError.recoveryChanged }
      guard conflicts.allSatisfy({
        $0.kind == conflict.kind && $0.domainID == conflict.domainID && $0.format == conflict.format
          && $0.payload == conflict.payload
      }) else { throw SnipLibraryError.invalidStore }

      let loaded = try Self.load(context: context, seenRequestIDs: seenRequestIDs)
      var state = loaded.state
      var waiting: WaitingSnipChange?
      if case .snip(let recovery) = review.recovery {
        // A waiting change without a required value looks as if nothing waits.
        let entity = Schema.entityName(for: StoredCloudEntityRecord.self)
        guard try !checkRows(container: container, {
          try $0.hasIncompleteRow(in: [entity], domainID: recovery.currentSnipID)
        }) else { throw SnipLibraryError.invalidStore }
        waiting = try Self.waitingChanges(
          snipIDs: [recovery.currentSnipID], namespaceKey: scope.rawValue, skipsDamage: false,
          context: context
        )[recovery.currentSnipID]
      }
      if let expectation {
        guard expectation.record == review.recovery else { throw SnipLibraryError.recoveryChanged }
        switch review.recovery {
        case .snip(let recovery):
          let current = state.snips.first { $0.id == recovery.currentSnipID }
          guard expectation.currentList == nil,
                expectation.currentSnip == current.map({ waiting?.applied(to: $0) ?? $0 })
          else { throw SnipLibraryError.recoveryChanged }
        case .list(let recovery):
          guard expectation.currentSnip == nil,
                expectation.currentList == state.lists.first(where: { $0.id == recovery.currentListID })
          else { throw SnipLibraryError.recoveryChanged }
        }
      }
      var promotedReview: RecoveredSnip?
      switch review.recovery {
      case .snip(let recovery):
        guard recovery.state == .pending,
          conflict.kind == CloudEntityKind.snip.rawValue,
          conflict.domainID == recovery.currentSnipID
        else { throw SnipLibraryError.recoveryChanged }
        let index = state.snips.firstIndex { $0.id == recovery.currentSnipID }
        // The review showed the waiting version as current, so settle from it, not from the text it
        // replaces. Its list isn't here yet, so the snip can't move there.
        if let waiting, let index {
          let shown = waiting.applied(to: state.snips[index])
          Self.apply(
            shown, fields: recovery.conflictingFields.subtracting([.placement]),
            to: &state.snips[index], state: state)
          // An edit based on the replaced text must not pass for one based on this text.
          state.snips[index].updatedAt = shown.updatedAt
        }
        try Self.resolve(
          recovery,
          choice: choice,
          state: &state,
          promotedReview: &promotedReview
        )
        if let waiting, let settled = state.snips.first(where: { $0.id == recovery.currentSnipID }) {
          var fields = recovery.conflictingFields
          switch choice {
          case .keepCurrent, .keepBoth: fields.remove(.placement)
          case .useRecovered, .editSnip, .editList: break
          }
          try waiting.settle(fields, as: settled)
        }
      case .list(let recovery):
        guard conflict.kind == CloudEntityKind.list.rawValue,
          conflict.domainID == recovery.currentListID
        else { throw SnipLibraryError.recoveryChanged }
        try Self.resolve(recovery, choice: choice, state: &state)
      }

      if choice == .keepBoth, var second = promotedReview?.recovered,
        !loaded.state.snips.contains(where: { $0.id == second.id }),
        let index = state.snips.firstIndex(where: { $0.id == second.id })
      {
        second.attachments = try ownFiles(
          for: second, sharedWith: loaded.state.snips, namespaceKey: scope.rawValue, context: context,
          createdFolders: &createdFolders)
        state.snips[index] = second
        promotedReview = promotedReview?.promoted(recovered: second)
      }
      try Self.validate(state)
      try Self.applyChanges(from: loaded, to: state, context: context)
      for conflict in conflicts { context.delete(conflict) }
      if let promotedReview {
        let payload = try Self.recoveryReviewData(
          StoredSnipRecoveryReview(
            conflictKey: review.conflictKey,
            recovery: .snip(promotedReview)
          )
        )
        for event in events { event.payload = payload }
      } else {
        for event in events { context.delete(event) }
      }
      try afterMutationBeforeSave()
      try lock.check()
      try save(context)
      seenRequestIDs = state.seenRequestIDs
      lastKnownState = state
      rememberAttachments(in: state)
    } catch {
      removeAttachmentDirectories(createdFolders)
      throw error
    }
    // The choice is saved, so a failed read must not report it as failed.
    return snapshot(sortedBy: .chronological)
  }

  /// A file's iCloud record names one snip, so the second snip gets records of its own for the
  /// uploads it shares with another. It also gets its own copy of each file that is here, and a
  /// failed copy stops the choice.
  private func ownFiles(
    for snip: Snip, sharedWith snips: [Snip], namespaceKey: String, context: ModelContext, createdFolders: inout [URL]
  ) throws -> [SnipAttachment] {
    let rows = Dictionary(
      try Self.cloudAttachmentPublications(namespaceKey: namespaceKey, context: context)
        .map { ($0.attachmentID, $0) }, uniquingKeysWith: { first, _ in first })
    let used = Dictionary(
      snips.flatMap(\.attachments).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var files: [SnipAttachment] = []
    for (position, original) in snip.attachments.enumerated() {
      guard let live = used[original.id] else {
        files.append(original)
        continue
      }
      let row = rows[original.id]
      let id = UUID()
      let source = localBytes(of: live, livePath: nil, digest: row?.sha256)?.url
      let copy = try source.map {
        try cloneFile(at: $0, for: id, named: original.fileName, createdFolders: &createdFolders)
      }
      // The file can have changed since sync or the library last recorded its size.
      let size = try source?.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
      let shared = row?.lifecycle.sharingPayload(localSource: copy)
      guard copy != nil || shared != nil else {
        files.append(original)
        continue
      }
      let file = SnipAttachment(
        id: id, fileName: original.fileName,
        relativePath: copy ?? CloudAttachmentCacheFiles.cacheRelativePath(
          namespaceKey: namespaceKey, attachmentID: id, fileName: original.fileName),
        contentType: original.contentType, byteCount: size ?? row?.byteCount ?? live.byteCount)
      files.append(file)
      // Without a finished upload to share, sync publishes the copy like any added file.
      guard let row, let shared else { continue }
      let publication = StoredCloudAttachmentPublication(
        namespaceKey: namespaceKey, attachmentID: id, snipID: snip.id, position: position,
        fileName: file.fileName, contentType: file.contentType, byteCount: row.byteCount, sha256: row.sha256,
        sourceRelativePath: copy,
        metadataIdentity: CloudTextStorageIdentity(
          zoneName: row.metadataZoneName, ownerName: row.metadataOwnerName,
          recordName: "a-\(id.uuidString.lowercased())"),
        payloadIdentity: row.payloadIdentity)
      publication.lifecycle = shared
      context.insert(publication)
    }
    return files
  }

  /// On APFS the copy shares its storage with the original until one of them changes.
  private func cloneFile(
    at source: URL, for attachmentID: UUID, named fileName: String, createdFolders: inout [URL]
  ) throws -> String {
    let path = Self.durableCopyPath(attachmentID: attachmentID, fileName: fileName)
    // A device that has only downloaded files has no attachment folder yet.
    try DurableFile.createDirectory(attachmentRootURL)
    var copy = try Self.validatedChild(relativePath: path, root: attachmentRootURL)
    let folder = copy.deletingLastPathComponent()
    try DurableFile.createDirectory(folder)
    createdFolders.append(folder)
    try FileManager.default.copyItem(at: source, to: copy)
    // A download is kept out of backups, and the copy starts with the same setting.
    var values = URLResourceValues()
    values.isExcludedFromBackup = false
    try copy.setResourceValues(values)
    try DurableFile.applyDataProtection(to: copy)
    try DurableFile.syncFile(copy)
    try DurableFile.syncDirectory(folder)
    return path
  }

  private static func resolve(
    _ recovery: RecoveredSnip,
    choice: SnipRecoveryChoice,
    state: inout SnipLibraryState,
    promotedReview: inout RecoveredSnip?
  ) throws {
    guard let index = state.snips.firstIndex(where: { $0.id == recovery.currentSnipID }) else {
      throw SnipLibraryError.snipNotFound
    }
    let provisional = state.snips.first { $0.id == recovery.id }
    if let provisional, provisional != recovery.recovered {
      throw SnipLibraryError.recoveryChanged
    }
    switch choice {
    case .keepCurrent:
      state.snips.removeAll { $0.id == recovery.id }
      return
    case .keepBoth:
      if let provisional {
        promotedReview = recovery.promoted(recovered: provisional)
        return
      }
      var promoted = recovery.recovered
      if !state.lists.contains(where: { $0.id == promoted.listID }) {
        promoted.listID = SnipList.inboxID
      }
      state.snips.append(promoted)
      state.seenRequestIDs.insert(promoted.requestID)
      promotedReview = recovery.promoted(recovered: promoted)
      return
    case .useRecovered:
      apply(recovery.recovered, fields: recovery.conflictingFields, to: &state.snips[index], state: state)
      state.snips.removeAll { $0.id == recovery.id }
    case .editSnip(let edited):
      apply(edited, fields: recovery.conflictingFields, to: &state.snips[index], state: state)
      state.snips.removeAll { $0.id == recovery.id }
    case .editList:
      throw SnipLibraryError.invalidRecoveryChoice
    }
  }

  private static func resolve(
    _ recovery: RecoveredListEdit,
    choice: SnipRecoveryChoice,
    state: inout SnipLibraryState
  ) throws {
    guard let index = state.lists.firstIndex(where: { $0.id == recovery.currentListID }) else {
      throw SnipLibraryError.invalidList
    }
    let candidate: SnipList
    switch choice {
    case .keepCurrent:
      return
    case .useRecovered:
      candidate = recovery.recovered
    case .editList(let edited):
      candidate = edited
    case .keepBoth, .editSnip:
      throw SnipLibraryError.invalidRecoveryChoice
    }
    if recovery.conflictingFields.contains(.name) {
      let cleanName = SnipListNameAllocator.cleaned(candidate.desiredName)
      guard !cleanName.isEmpty else { throw SnipLibraryError.invalidList }
      state.lists[index].name = cleanName
    }
    if recovery.conflictingFields.contains(.icon) {
      state.lists[index].systemImage = candidate.systemImage
    }
    if recovery.conflictingFields.contains(.color) {
      state.lists[index].color = candidate.color
    }
    state = SnipLibraryState(
      snips: state.snips,
      lists: state.lists,
      seenRequestIDs: state.seenRequestIDs
    )
  }

  private static func apply(
    _ candidate: Snip,
    fields: Set<RecoveredSnipField>,
    to current: inout Snip,
    state: SnipLibraryState
  ) {
    if fields.contains(.text) { current.content = candidate.content }
    if fields.contains(.source) { current.source = candidate.source }
    if fields.contains(.done) {
      // A pinned snip can't be Done, so choosing Done unpins it.
      if candidate.isDone { current.pinnedAt = nil }
      current.isDone = candidate.isDone
      current.doneAt = candidate.doneAt
    }
    if fields.contains(.placement) {
      current.listID = state.lists.contains(where: { $0.id == candidate.listID })
        ? candidate.listID : SnipList.inboxID
      current.manualSortKey = candidate.manualSortKey
    }
    current.updatedAt = max(current.updatedAt, candidate.updatedAt)
  }

  private static func recoveryReviews(
    namespaceKey: String,
    context: ModelContext
  ) throws -> [StoredSnipRecoveryReview] {
    try context.fetch(FetchDescriptor<StoredCloudRecoveryEvent>())
      .filter {
        $0.namespaceKey == namespaceKey && $0.eventKey.hasPrefix(recoveryReviewPrefix)
      }
      .map(recoveryReview(from:))
      .reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
  }

  /// Keeping both versions of a conflict adds the recovered snip, whose files the current snip
  /// may no longer use.
  static func pendingRecoveryAttachments(context: ModelContext) throws -> [SnipAttachment] {
    try context.fetch(FetchDescriptor<StoredCloudRecoveryEvent>())
      .filter { $0.eventKey.hasPrefix(recoveryReviewPrefix) }
      .flatMap { event -> [SnipAttachment] in
        guard case .snip(let item) = try recoveryReview(from: event).recovery,
          item.state == .pending
        else { return [] }
        return item.recovered.attachments
      }
  }

  private static func recoveryReview(
    from event: StoredCloudRecoveryEvent
  ) throws -> StoredSnipRecoveryReview {
    guard let envelope = CloudWirePayloadEnvelope.decode(event.payload),
      envelope.format == .fullRecordV1
    else { throw SnipLibraryError.invalidStore }
    let review = try JSONDecoder().decode(
      StoredSnipRecoveryReview.self,
      from: envelope.payload
    )
    guard review.storageVersion == 1,
      event.eventKey == recoveryEventKey(review.recovery.id)
    else { throw SnipLibraryError.invalidStore }
    try validate(review.recovery)
    return review
  }

  private static func validate(_ recovery: SnipRecoveryRecord) throws {
    switch recovery {
    case .snip(let item):
      guard item.id == item.recovered.id,
        item.id != item.currentSnipID,
        !item.conflictingFields.isEmpty
      else { throw CloudFullStorageError.invalidConflictReplay }
    case .list(let item):
      guard item.recovered.id == item.currentListID,
        !item.conflictingFields.isEmpty
      else { throw CloudFullStorageError.invalidConflictReplay }
    }
  }

  private static func recoveryReviewData(_ review: StoredSnipRecoveryReview) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try CloudWirePayloadEnvelope(
      format: .fullRecordV1,
      payload: encoder.encode(review)
    ).encoded()
  }

  static func recoveryEventKey(_ id: UUID) -> String {
    "\(recoveryReviewPrefix)\(id.uuidString.lowercased())"
  }

  /// Snips whose accepted change waits for a list that hasn't arrived. Listing reviews skips a
  /// damaged change, because turning sync off lists them too. Settling one refuses it.
  private static func waitingChanges(
    snipIDs: Set<UUID>, namespaceKey: String, skipsDamage: Bool, context: ModelContext
  ) throws -> [UUID: WaitingSnipChange] {
    guard !snipIDs.isEmpty else { return [:] }
    // Matches on the row ID, because reading a missing `domainID` from a damaged row crashes.
    let snipIDsByRow = Dictionary(uniqueKeysWithValues: snipIDs.map {
      (StoredCloudEntityRecord.domainKey(
        namespaceKey: namespaceKey, reference: CloudEntityReference(kind: .snip, domainID: $0)), $0)
    })
    let rowIDs = Array(snipIDsByRow.keys)
    let rows = try context.fetch(FetchDescriptor<StoredCloudEntityRecord>(
      predicate: #Predicate { rowIDs.contains($0.id) }
    ))
    return try Dictionary(grouping: rows, by: \.id).reduce(into: [:]) { result, group in
      guard let snipID = snipIDsByRow[group.key] else { return }
      do {
        result[snipID] = try waitingChange(of: snipID, in: group.value)
      } catch where skipsDamage {}
    }
  }

  private static func waitingChange(
    of snipID: UUID, in rows: [StoredCloudEntityRecord]
  ) throws -> WaitingSnipChange? {
    guard rows.count == 1, let row = rows.first else { throw SnipLibraryError.invalidStore }
    guard row.isDeferred, let data = row.deferredMutationData else { return nil }
    guard let stored = try? JSONDecoder().decode(CloudDeferredLocalMutation.self, from: data)
    else { throw SnipLibraryError.invalidStore }
    guard case .exactSnip(let before) = stored.precondition,
      case .upsertSnip(let incoming) = stored.mutation
    else { return nil }
    guard before.snipID == snipID, incoming.snipID == snipID else { throw SnipLibraryError.invalidStore }
    return WaitingSnipChange(row: row, stored: stored, before: before, incoming: incoming)
  }
}

/// A fetched change to a snip that stays out of the library until its list arrives.
private struct WaitingSnipChange {
  let row: StoredCloudEntityRecord
  let stored: CloudDeferredLocalMutation
  let before: CloudLocalSnipMutation
  let incoming: CloudLocalSnipMutation

  /// The snip once the list arrives. An edit made since the fetch wins, as it does then.
  func applied(to snip: Snip) -> Snip {
    var result = snip
    result.updatedAt = incoming.updatedAt
    if snip.content == before.content { result.content = incoming.content }
    if snip.source == before.source { result.source = incoming.source }
    if snip.pinnedAt == before.pinnedAt { result.pinnedAt = incoming.pinnedAt }
    if snip.isDone == before.isDone { result.isDone = incoming.isDone }
    if snip.doneAt == before.doneAt { result.doneAt = incoming.doneAt }
    if snip.listID == before.listID, snip.manualSortKey == before.orderKey {
      result.listID = incoming.listID
      result.manualSortKey = incoming.orderKey
    }
    return result
  }

  /// Makes the change agree with the settled values, so that the list's arrival can't replace them.
  /// Both sides of it change, so that a later edit still counts as an edit.
  func settle(_ fields: Set<RecoveredSnipField>, as settled: Snip) throws {
    row.deferredMutationData = try JSONEncoder().encode(CloudDeferredLocalMutation(
      precondition: .exactSnip(before.replacing(fields, from: settled)),
      mutation: .upsertSnip(incoming.replacing(fields, from: settled)),
      wasMaterializedBeforeDeferral: stored.wasMaterializedBeforeDeferral,
      hasUnresolvedLegacyAbsence: stored.hasUnresolvedLegacyAbsence,
      graphRepair: stored.graphRepair
    ))
    row.localRevision += 1
  }
}

private extension CloudLocalSnipMutation {
  func replacing(_ fields: Set<RecoveredSnipField>, from snip: Snip) -> Self {
    let takesDone = fields.contains(.done)
    let takesPlacement = fields.contains(.placement)
    return Self(
      snipID: snipID,
      requestID: requestID,
      createdAt: createdAt,
      updatedAt: updatedAt,
      content: fields.contains(.text) ? snip.content : content,
      origin: origin,
      source: fields.contains(.source) ? snip.source : source,
      listID: takesPlacement ? snip.listID : listID,
      isDone: takesDone ? snip.isDone : isDone,
      doneAt: takesDone ? snip.doneAt : doneAt,
      pinnedAt: takesDone && snip.isDone ? nil : pinnedAt,
      orderKey: takesPlacement ? snip.manualSortKey : orderKey
    )
  }
}
