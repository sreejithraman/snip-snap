import Darwin
import Foundation
import SnipSnapCore
import SwiftData
import UniformTypeIdentifiers

final class SnipStoreFileLock {
  private let descriptor: Int32
  private let backgroundActivity: SnipStoreBackgroundActivity?
  private let trace: RuntimeTrace.Span

  init(url: URL, runtimeTrace: RuntimeTrace = .live) throws {
    let trace = runtimeTrace.span(.database)
    self.trace = trace
    var activity: SnipStoreBackgroundActivity?
    var opened: Int32 = -1
    var locked = false
    do {
      activity = try SnipStoreBackgroundActivity.begin(trace: trace)
      opened = Darwin.open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
      guard opened >= 0 else { throw SnipLibraryError.storeUnavailable }
      trace.waitingForLock()
      if let activity {
        while flock(opened, LOCK_EX | LOCK_NB) != 0 {
          guard errno == EWOULDBLOCK || errno == EINTR else {
            throw SnipLibraryError.storeUnavailable
          }
          try activity.check()
          Thread.sleep(forTimeInterval: 0.01)
        }
      } else {
        guard flock(opened, LOCK_EX) == 0 else { throw SnipLibraryError.storeUnavailable }
      }
      locked = true
      trace.acquiredLock()
      try activity?.check()
      descriptor = opened
      backgroundActivity = activity
    } catch {
      if opened >= 0 { Darwin.close(opened) }
      if locked { trace.releasedLock() }
      activity?.finish()
      trace.mark(.accessEnded)
      throw error
    }
  }

  func check() throws {
    try backgroundActivity?.check()
  }

  deinit {
    flock(descriptor, LOCK_UN)
    Darwin.close(descriptor)
    trace.releasedLock()
    backgroundActivity?.finish()
    trace.mark(.accessEnded)
  }
}

/// What a snip store was asked to do. Tests count these for work their own task starts.
enum SnipStoreUse {
  case open, fullRead

  @TaskLocal static var observer: (@Sendable (SnipStoreUse) -> Void)?
}

/// A durable local snip library backed by record-based SwiftData storage.
public actor SwiftDataSnipLibrary: SnipLibrary {
  struct LoadedStore {
    let state: SnipLibraryState
    let snips: [StoredSnipRecord]
    let lists: [StoredListRecord]
    let attachments: [StoredAttachmentRecord]
    let references: [StoredSnipAttachmentReference]
    let requests: [StoredRequestRecord]
    let metadata: [StoredLibraryMetadataRecord]

    var isEmpty: Bool {
      snips.isEmpty && lists.isEmpty && attachments.isEmpty && references.isEmpty
        && requests.isEmpty && metadata.isEmpty
    }
  }

  private struct PreparedAttachments {
    var attachments: [SnipAttachment]
    var createdDirectories: [URL]
  }

  let lockURL: URL
  let attachmentRootURL: URL
  let attachmentCacheRootURL: URL
  let retirementMarkers: StoreRetirementMarkers
  private(set) var container: ModelContainer?
  let isAvailable: Bool
  let checksCloudEnrollment: Bool
  let afterMutationBeforeSave: @Sendable () throws -> Void
  let beforeImportCommit: @Sendable () async throws -> Void
  let diagnostics: AppDiagnosticRecorder
  var seenRequestIDs: Set<UUID>
  var knownAttachmentPaths: [UUID: String]
  var lastKnownState: SnipLibraryState
  /// Whether a full read has checked the store and added what a new or older store lacks.
  private var isPrepared = false

  deinit {
    SnipStoreContainerCleanup.release(&container)
  }

  public init(storeURL: URL = SwiftDataSnipLibrary.defaultStoreURL()) throws {
    try self.init(storeURL: storeURL, afterMutationBeforeSave: {})
  }

  /// With `readsOnOpen` false, the first snapshot, archive or command does the opening read.
  package init(
    storeURL: URL,
    attachmentCacheRootURL: URL? = nil,
    checksCloudEnrollment: Bool = true,
    readsOnOpen: Bool = true,
    afterMutationBeforeSave: @escaping @Sendable () throws -> Void = {},
    beforeImportCommit: @escaping @Sendable () async throws -> Void = {},
    resetRetiredTextNamespace: CloudSyncNamespaceKey? = nil,
    metadataBackfillHook: @escaping @Sendable (LibraryMetadataBackfillPoint) throws -> Void = { _ in },
    diagnostics: AppDiagnosticRecorder = .live
  ) throws {
    self.diagnostics = diagnostics
    self.checksCloudEnrollment = checksCloudEnrollment
    let directory = storeURL.deletingLastPathComponent()
    try DurableFile.createDirectory(directory)
    let lockURL = storeURL.appendingPathExtension("lock")
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let container: ModelContainer
    do {
      container = try Self.makeContainer(storeURL: storeURL)
    } catch {
      throw SnipLibraryError.invalidStore
    }

    let attachmentRootURL = Self.attachmentRootURL(forStoreURL: storeURL)
    self.lockURL = lockURL
    self.attachmentRootURL = attachmentRootURL
    self.attachmentCacheRootURL = attachmentCacheRootURL ?? attachmentRootURL
    retirementMarkers = StoreRetirementMarkers(storeURL: storeURL)
    self.container = container
    isAvailable = true
    self.afterMutationBeforeSave = afterMutationBeforeSave
    self.beforeImportCommit = beforeImportCommit
    seenRequestIDs = []
    knownAttachmentPaths = [:]
    lastKnownState = SnipLibraryState(snips: [], lists: [.inbox], seenRequestIDs: [])

    guard readsOnOpen else { return }
    let (context, loaded) = try Self.prepareStore(
      container: container, lock: lock, metadataBackfillHook: metadataBackfillHook
    )
    isPrepared = true
    if let resetRetiredTextNamespace {
      try Self.resetRetiredTextSync(namespaceKey: resetRetiredTextNamespace, context: context)
      try lock.check()
      try context.save()
    }
    seenRequestIDs = loaded.state.seenRequestIDs
    lastKnownState = loaded.state
    knownAttachmentPaths = Dictionary(
      loaded.attachments.map { ($0.id, $0.relativePath) },
      uniquingKeysWith: { first, _ in first }
    )
    // A pending delete toast may be the only reference to an attachment.
    // SnipLibraryUserActions prunes after that brief recovery window ends.
  }

  private static func prepareStore(
    container: ModelContainer,
    lock: SnipStoreFileLock,
    metadataBackfillHook: (LibraryMetadataBackfillPoint) throws -> Void = { _ in }
  ) throws -> (context: ModelContext, loaded: LoadedStore) {
    var context = makeContext(container: container)
    var loaded = try load(context: context, seenRequestIDs: [])
    if loaded.lists.isEmpty {
      guard loaded.isEmpty else { throw SnipLibraryError.invalidStore }
      context.insert(StoredListRecord(.inbox))
      try lock.check()
      try context.save()
      context = makeContext(container: container)
      loaded = try load(context: context, seenRequestIDs: [])
    }
    if try backfillLibraryMetadata(loaded, context: context) {
      try metadataBackfillHook(.beforeSave)
      try lock.check()
      try context.save()
      try metadataBackfillHook(.afterSave)
      context = makeContext(container: container)
      loaded = try load(context: context, seenRequestIDs: [])
    }
    try validate(loaded.state)
    return (context, loaded)
  }

  /// Reads the whole store under the caller's lock.
  private func readStore(
    container: ModelContainer,
    lock: SnipStoreFileLock
  ) throws -> (context: ModelContext, loaded: LoadedStore) {
    if isPrepared {
      let context = Self.makeContext(container: container)
      return (context, try Self.load(context: context, seenRequestIDs: seenRequestIDs))
    }
    let prepared = try Self.prepareStore(container: container, lock: lock)
    isPrepared = true
    return prepared
  }

  private init(unavailableAt storeURL: URL) {
    diagnostics = .live
    let attachmentRootURL = Self.attachmentRootURL(forStoreURL: storeURL)
    lockURL = storeURL.appendingPathExtension("lock")
    self.attachmentRootURL = attachmentRootURL
    attachmentCacheRootURL = attachmentRootURL
    retirementMarkers = StoreRetirementMarkers(storeURL: storeURL)
    container = nil
    isAvailable = false
    checksCloudEnrollment = true
    afterMutationBeforeSave = {}
    beforeImportCommit = {}
    seenRequestIDs = []
    knownAttachmentPaths = [:]
    lastKnownState = SnipLibraryState(snips: [], lists: [.inbox], seenRequestIDs: [])
  }

  public static func unavailable(
    storeURL: URL = SwiftDataSnipLibrary.defaultStoreURL()
  ) -> SwiftDataSnipLibrary {
    SwiftDataSnipLibrary(unavailableAt: storeURL)
  }

  public static func defaultStoreURL(fileManager: FileManager = .default) -> URL {
    defaultStoreURL(
      fileManager: fileManager,
      environment: ProcessInfo.processInfo.environment
    )
  }

  package static func defaultStoreURL(
    fileManager: FileManager,
    environment: [String: String],
    infoDictionary: [String: Any]? = Bundle.main.infoDictionary
  ) -> URL {
    if let jsonOverride = LocalSnipStorePaths.storePathOverride(
      environment: environment, infoDictionary: infoDictionary
    )
    {
      return URL(fileURLWithPath: jsonOverride)
        .deletingLastPathComponent()
        .appendingPathComponent("Local", isDirectory: true)
        .appendingPathComponent("snips.store", isDirectory: false)
    }
    let base =
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? fileManager.temporaryDirectory
    return
      base
      .appendingPathComponent("Snip Snap", isDirectory: true)
      .appendingPathComponent("Local", isDirectory: true)
      .appendingPathComponent("snips.store", isDirectory: false)
  }

  package static func attachmentRootURL(forStoreURL storeURL: URL) -> URL {
    storeURL.deletingLastPathComponent()
      .appendingPathComponent("Attachments", isDirectory: true)
  }

  /// The marker files that earlier builds wrote to retire a mode store, beside its SwiftData
  /// files. The read-only marker stops content writes; the quarantine record says the store's
  /// synced state is cleared. Current builds only read and remove them.
  struct StoreRetirementMarkers: Sendable {
    enum Phase { case writable, readOnly, quarantined }

    let readOnlyURL: URL
    let quarantineURL: URL

    init(storeURL: URL) {
      let directory = storeURL.deletingLastPathComponent()
      readOnlyURL = directory.appendingPathComponent(
        ".snipsnap-read-only-recovery",
        isDirectory: false
      )
      quarantineURL = directory.appendingPathComponent(
        ".snipsnap-recovery-quarantine-complete",
        isDirectory: false
      )
    }

    /// A quarantine record without the read-only marker is left by an interrupted cleanup, so
    /// that store counts as writable.
    var phase: Phase {
      guard FileManager.default.fileExists(atPath: readOnlyURL.path) else { return .writable }
      return FileManager.default.fileExists(atPath: quarantineURL.path) ? .quarantined : .readOnly
    }

    /// Removes the quarantine record first, so it never outlives the read-only marker.
    func restore() throws {
      try Self.removeIfPresent(quarantineURL)
      try Self.removeIfPresent(readOnlyURL)
    }

    static func removeIfPresent(_ url: URL) throws {
      guard FileManager.default.fileExists(atPath: url.path) else { return }
      try FileManager.default.removeItem(at: url)
    }
  }

  public func snapshot(sortedBy sortMode: SnipSortMode) -> SnipLibrarySnapshot {
    _ = try? checkedSnapshot(sortedBy: sortMode)
    return makeSnapshot(state: lastKnownState, sortedBy: sortMode)
  }

  public func checkedSnapshot(sortedBy sortMode: SnipSortMode) throws -> SnipLibrarySnapshot {
    guard let container, isAvailable else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let state = try readStore(container: container, lock: lock).loaded.state
    remember(state)
    return makeSnapshot(state: state, sortedBy: sortMode)
  }

  public func archive() async throws -> SnipLibraryArchive {
    guard let container, isAvailable else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let state = try readStore(container: container, lock: lock).loaded.state
    try Self.validate(state)
    return SnipLibraryArchive(
      snips: state.snips,
      lists: state.allLists(),
      seenRequestIDs: state.seenRequestIDs,
      attachmentURLs: try Dictionary(
        state.snips.flatMap(\.attachments).map {
          ($0.id, try attachmentURL(relativePath: $0.relativePath))
        },
        uniquingKeysWith: { first, _ in first }
      )
    )
  }

  public func perform(
    _ command: SnipLibraryCommand,
    sortedBy sortMode: SnipSortMode
  ) throws -> SnipLibraryUpdate {
    try change(sortedBy: sortMode, decide: { _ in command })
  }

  /// Nothing here suspends. It is `async` because async callers would otherwise pick the protocol's
  /// default, which reads the library again for each step.
  public func performWithResult(
    sortedBy sortMode: SnipSortMode,
    retainingAttachments: SnipAttachmentRetention?,
    decide: @escaping SnipLibraryDecision
  ) async throws -> SnipLibraryCommandResult {
    var result: SnipLibraryCommandResult?
    var before: SnipLibrarySnapshot?
    let update = try change(
      sortedBy: sortMode,
      decide: { state in
        let current = makeSnapshot(state: state, sortedBy: sortMode)
        before = current
        return try decide(current)
      },
      afterSave: { update, lock in
        guard let before else { return }
        let change = SnipLibraryCommandResult(before: before, update: update)
        result = change
        // No other writer can hold a new file here: the store lock covers the save and this sweep.
        guard change.didChange, let retainingAttachments, (try? lock.check()) != nil else { return }
        pruneAttachmentFiles(retaining: retainingAttachments(before), snips: update.snapshot.snips)
      }
    )
    return result ?? SnipLibraryCommandResult(before: update.snapshot)
  }

  /// Reads the store, applies the command `decide` picks, and saves, all under one store lock.
  /// `afterSave` runs before the lock is released, and only when a command ran.
  private func change(
    sortedBy sortMode: SnipSortMode,
    decide: (SnipLibraryState) throws -> SnipLibraryCommand?,
    afterSave: (SnipLibraryUpdate, SnipStoreFileLock) -> Void = { _, _ in }
  ) throws -> SnipLibraryUpdate {
    guard let container, isAvailable else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let (context, loaded) = try readStore(container: container, lock: lock)
    try Self.validate(loaded.state)
    guard let command = try decide(loaded.state) else {
      remember(loaded.state)
      return SnipLibraryUpdate(
        snapshot: makeSnapshot(state: loaded.state, sortedBy: sortMode), outcome: .none
      )
    }
    try requireContentWritesAllowed(context: context)
    knownAttachmentPaths.merge(
      loaded.attachments.map { ($0.id, $0.relativePath) },
      uniquingKeysWith: { _, latest in latest }
    )
    var state = loaded.state
    var createdDirectories: [URL] = []
    let outcome: SnipLibraryOutcome

    do {
      outcome = try state.perform(
        command,
        prepareAttachments: { sourceURLs, currentSnips in
          let prepared = try self.prepareAttachments(sourceURLs, currentSnips: currentSnips)
          createdDirectories.append(contentsOf: prepared.createdDirectories)
          return prepared.attachments
        },
        pruneAttachments: { retainedIDs, currentSnips in
          self.pruneAttachmentFiles(retaining: retainedIDs, snips: currentSnips)
        }
      )
      for index in state.snips.indices where state.snips[index].origin == .agent {
        let snip = state.snips[index]
        state.snips[index].source = StoredSnipRecord.persistedSource(for: snip).decoded(origin: snip.origin)
      }
      let storedRequestIDs = Set(loaded.requests.map(\.id))
      let hasNewRequestIDs = !state.seenRequestIDs.subtracting(storedRequestIDs).isEmpty
      if state.snips != loaded.state.snips || state.lists != loaded.state.lists
        || hasNewRequestIDs
      {
        try Self.applyChanges(from: loaded, to: state, context: context)
        try afterMutationBeforeSave()
        try lock.check()
        try context.save()
      }
      LoadProbe.saved(context, state)
    } catch {
      context.rollback()
      removeAttachmentDirectories(createdDirectories)
      throw error
    }
    remember(state)
    let update = SnipLibraryUpdate(
      snapshot: makeSnapshot(state: state, sortedBy: sortMode), outcome: outcome
    )
    afterSave(update, lock)
    return update
  }

  private func remember(_ state: SnipLibraryState) {
    seenRequestIDs = state.seenRequestIDs
    lastKnownState = state
    rememberAttachments(in: state)
  }

  private func pruneAttachmentFiles(retaining retainedIDs: Set<UUID>, snips: [Snip]) {
    let attachments = snips.flatMap(\.attachments)
    let liveIDs = Set(attachments.map(\.id)).union(retainedIDs)
    let retainedPaths = Set(liveIDs.compactMap { knownAttachmentPaths[$0] })
      .union(retainedIDs.map { "\($0.uuidString)/" })
    Self.removeUnreferencedAttachmentDirectories(
      at: attachmentRootURL,
      keeping: retainedPaths.union(attachments.map(\.relativePath))
    )
    knownAttachmentPaths = knownAttachmentPaths.filter { liveIDs.contains($0.key) }
  }

  static func makeContext(container: ModelContainer) -> ModelContext {
    let context = ModelContext(container)
    context.autosaveEnabled = false
    return context
  }

  static func makeContainer(storeURL: URL) throws -> ModelContainer {
    SnipStoreUse.observer?(.open)
    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    let configuration = ModelConfiguration(
      "SnipSnapLocal",
      schema: schema,
      url: storeURL,
      cloudKitDatabase: .none
    )
    return try ModelContainer(
      for: schema,
      migrationPlan: SnipSnapSchemaMigrationPlan.self,
      configurations: [configuration]
    )
  }

  private func makeSnapshot(
    state: SnipLibraryState,
    sortedBy sortMode: SnipSortMode
  ) -> SnipLibrarySnapshot {
    let orderedSnips = state.allSnips(sortMode: sortMode)
    return SnipLibrarySnapshot(
      snips: orderedSnips,
      lists: state.allLists(),
      attachmentURLs: Dictionary(
        orderedSnips.flatMap(\.attachments).compactMap {
          guard let url = try? attachmentURL(relativePath: $0.relativePath) else { return nil }
          return FileManager.default.fileExists(atPath: url.path) ? ($0.id, url) : nil
        },
        uniquingKeysWith: { first, _ in first }
      )
    )
  }

  private func prepareAttachments(
    _ sourceURLs: [URL],
    currentSnips: [Snip]
  ) throws -> PreparedAttachments {
    guard !sourceURLs.isEmpty else {
      return PreparedAttachments(attachments: [], createdDirectories: [])
    }
    let existingByPath = try Dictionary(
      currentSnips.flatMap(\.attachments).map { attachment in
        (
          try attachmentURL(relativePath: attachment.relativePath).standardizedFileURL
            .path,
          attachment
        )
      },
      uniquingKeysWith: { first, _ in first }
    )
    var prepared: [SnipAttachment] = []
    var createdDirectories: [URL] = []
    do {
      for sourceURL in sourceURLs {
        if let existing = existingByPath[sourceURL.standardizedFileURL.path] {
          if !prepared.contains(where: { $0.id == existing.id }) { prepared.append(existing) }
          continue
        }
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if didAccess { sourceURL.stopAccessingSecurityScopedResource() } }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory),
          !isDirectory.boolValue
        else { throw SnipLibraryError.attachmentCopyFailed }
        let id = UUID()
        let relativePath = "\(id.uuidString)/\(sourceURL.lastPathComponent)"
        let destination = attachmentRootURL.appendingPathComponent(relativePath)
        let destinationDirectory = destination.deletingLastPathComponent()
        try DurableFile.createDirectory(destinationDirectory)
        createdDirectories.append(destinationDirectory)
        do {
          _ = try AttachmentFileIO.copyRegularFile(from: sourceURL, to: destination)
        } catch SnipLibraryError.invalidStore {
          // The unreadable source is the user's file, not this store.
          throw SnipLibraryError.attachmentCopyFailed
        }
        try DurableFile.syncFile(destination)
        try DurableFile.syncDirectory(destinationDirectory)
        let values = try destination.resourceValues(forKeys: [.fileSizeKey])
        let contentType = (try? destination.resourceValues(forKeys: [.contentTypeKey]))?
          .contentType?.identifier
          ?? UTType(filenameExtension: destination.pathExtension)?.identifier
        prepared.append(
          SnipAttachment(
            id: id,
            fileName: sourceURL.lastPathComponent,
            relativePath: relativePath,
            contentType: contentType,
            byteCount: Int64(values.fileSize ?? 0)
          ))
      }
      return PreparedAttachments(attachments: prepared, createdDirectories: createdDirectories)
    } catch {
      removeAttachmentDirectories(createdDirectories)
      throw error
    }
  }

  func rememberAttachments(in state: SnipLibraryState) {
    knownAttachmentPaths.merge(
      state.snips.flatMap(\.attachments).map { ($0.id, $0.relativePath) },
      uniquingKeysWith: { _, latest in latest }
    )
  }

  func attachmentURL(relativePath: String) throws -> URL {
    guard relativePath.hasPrefix("CloudDownloads/") else {
      return try CloudAttachmentCacheFiles.validatedChild(
        relativePath: relativePath,
        root: attachmentRootURL
      )
    }
    return try cloudAttachmentFiles.cacheFileURL(domainRelativePath: relativePath)
  }

  func removeAttachmentDirectories(_ directories: [URL]) {
    for directory in directories { try? FileManager.default.removeItem(at: directory) }
  }

  static func removeUnreferencedAttachmentDirectories(
    at rootURL: URL,
    keeping relativePaths: Set<String>
  ) {
    var keptDirectories = Set(
      relativePaths.compactMap {
        $0.split(separator: "/", maxSplits: 1).first.map(String.init)
      })
    keptDirectories.insert("CloudDownloads")
    guard
      let directories = try? FileManager.default.contentsOfDirectory(
        at: rootURL,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      )
    else { return }
    for directory in directories where !keptDirectories.contains(directory.lastPathComponent) {
      try? FileManager.default.removeItem(at: directory)
    }
  }

  static func load(
    context: ModelContext,
    seenRequestIDs: Set<UUID>
  ) throws -> LoadedStore {
    SnipStoreUse.observer?(.fullRead)
    let storedSnips = try context.fetch(FetchDescriptor<StoredSnipRecord>())
    let storedLists = try context.fetch(FetchDescriptor<StoredListRecord>())
    let storedAttachments = try context.fetch(FetchDescriptor<StoredAttachmentRecord>())
    let storedReferences = try context.fetch(FetchDescriptor<StoredSnipAttachmentReference>())
    let storedRequests = try context.fetch(FetchDescriptor<StoredRequestRecord>())
    let storedMetadata = try context.fetch(FetchDescriptor<StoredLibraryMetadataRecord>())
    let pinsByID = Dictionary(uniqueKeysWithValues:
      try context.fetch(FetchDescriptor<StoredSnipPinRecord>()).map { ($0.id, $0.pinnedAt) })
    let doneDatesByID = Dictionary(uniqueKeysWithValues:
      try context.fetch(FetchDescriptor<StoredSnipDoneRecord>()).map { ($0.id, $0.doneAt) })
    let metadataByID = Dictionary(uniqueKeysWithValues: storedMetadata.map { ($0.id, $0) })
    let attachmentsByID = Dictionary(uniqueKeysWithValues: storedAttachments.map { ($0.id, $0) })
    let referencesBySnip = Dictionary(grouping: storedReferences, by: \.snipID)
    let snips = try storedSnips.map { record -> Snip in
      guard let origin = SnipOrigin(rawValue: record.origin) else {
        throw SnipLibraryError.invalidStore
      }
      return Snip(
        id: record.id,
        requestID: record.requestID,
        createdAt: record.createdAt,
        updatedAt: record.updatedAt,
        content: record.content,
        origin: origin,
        source: record.source(origin: origin),
        listID: record.listID,
        isDone: record.isDone,
        doneAt: doneDatesByID[record.id],
        pinnedAt: pinsByID[record.id],
        manualPosition: record.manualPosition,
        manualSortKey: try metadataByID[
          StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: record.id)
        ].map { try SnipOrderKey(data: $0.orderKeyData) },
        attachments: try (referencesBySnip[record.id] ?? []).sorted { $0.position < $1.position }
          .map { reference in
            guard let attachment = attachmentsByID[reference.attachmentID] else {
              throw SnipLibraryError.invalidStore
            }
            return SnipAttachment(
              id: attachment.id,
              fileName: attachment.fileName,
              relativePath: attachment.relativePath,
              contentType: attachment.contentType,
              byteCount: attachment.byteCount
            )
          }
      )
    }
    let lists = try storedLists.map { record in
      let metadata = metadataByID[
        StoredLibraryMetadataRecord.identifier(kind: .list, domainID: record.id)
      ]
      return SnipList(
        id: record.id,
        desiredName: metadata?.desiredName ?? record.name,
        resolvedName: record.name,
        systemImage: record.systemImage,
        color: record.color,
        sortKey: try metadata.map { try SnipOrderKey(data: $0.orderKeyData) }
          ?? .legacy(Int64(record.position))
      )
    }
    let loadedStore = LoadedStore(
      state: SnipLibraryState(
        snips: snips,
        lists: lists,
        seenRequestIDs: seenRequestIDs
          .union(storedRequests.map(\.id))
          .union(snips.map(\.requestID))
      ),
      snips: storedSnips,
      lists: storedLists,
      attachments: storedAttachments,
      references: storedReferences,
      requests: storedRequests,
      metadata: storedMetadata
    )
    LoadProbe.loaded(context, loadedStore.state)
    return loadedStore
  }

  private static func backfillLibraryMetadata(
    _ loaded: LoadedStore,
    context: ModelContext
  ) throws -> Bool {
    var known = Set(loaded.metadata.map(\.id))
    var changed = false
    let listByID = Dictionary(uniqueKeysWithValues: loaded.state.lists.map { ($0.id, $0) })
    for record in loaded.lists {
      let id = StoredLibraryMetadataRecord.identifier(kind: .list, domainID: record.id)
      if known.insert(id).inserted {
        guard let list = listByID[record.id] else { throw SnipLibraryError.invalidStore }
        context.insert(
          StoredLibraryMetadataRecord(
            kind: .list,
            domainID: record.id,
            orderKey: list.sortKey,
            desiredName: list.desiredName
          )
        )
        changed = true
      }
    }
    let snipByID = Dictionary(uniqueKeysWithValues: loaded.state.snips.map { ($0.id, $0) })
    for record in loaded.snips {
      let id = StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: record.id)
      if known.insert(id).inserted {
        guard let snip = snipByID[record.id] else { throw SnipLibraryError.invalidStore }
        context.insert(
          StoredLibraryMetadataRecord(
            kind: .snip,
            domainID: record.id,
            orderKey: snip.manualSortKey,
            legacyPosition: record.manualPosition,
            legacyOrderKey: snip.manualSortKey
          )
        )
        changed = true
      }
    }
    return changed
  }

  package static func validate(_ state: SnipLibraryState) throws {
    guard !state.lists.isEmpty,
      Set(state.lists.map(\.id)).count == state.lists.count,
      Set(state.lists.map { SnipListNameAllocator.normalized($0.name) }).count
        == state.lists.count,
      state.lists.contains(where: { $0.id == SnipList.inboxID }),
      Set(state.snips.map(\.listID)).isSubset(of: Set(state.lists.map(\.id)))
    else { throw SnipLibraryError.invalidStore }
  }

  static func applyChanges(
    from loaded: LoadedStore,
    to state: SnipLibraryState,
    context: ModelContext
  ) throws {
    let storedRequestIDs = Set(loaded.requests.map(\.id))
    for id in state.seenRequestIDs.subtracting(storedRequestIDs) {
      context.insert(StoredRequestRecord(id: id))
    }

    let oldSnips = Dictionary(uniqueKeysWithValues: loaded.state.snips.map { ($0.id, $0) })
    let newSnips = Dictionary(uniqueKeysWithValues: state.snips.map { ($0.id, $0) })
    let snipRecords = Dictionary(uniqueKeysWithValues: loaded.snips.map { ($0.id, $0) })
    for id in Set(oldSnips.keys).subtracting(newSnips.keys) {
      if let record = snipRecords[id] { context.delete(record) }
      try context.setSnipPinnedAt(nil, id: id)
      try context.setSnipDoneAt(nil, id: id)
    }
    for (id, snip) in newSnips where oldSnips[id] != snip {
      try context.setSnipPinnedAt(snip.pinnedAt, id: id)
      if oldSnips[id]?.doneAt != snip.doneAt { try context.setSnipDoneAt(snip.doneAt, id: id) }
      if let record = snipRecords[id] {
        record.update(from: snip)
      } else {
        context.insert(StoredSnipRecord(snip))
      }
    }

    let oldLists = Dictionary(uniqueKeysWithValues: loaded.state.lists.map { ($0.id, $0) })
    let newLists = Dictionary(uniqueKeysWithValues: state.lists.map { ($0.id, $0) })
    let listRecords = Dictionary(uniqueKeysWithValues: loaded.lists.map { ($0.id, $0) })
    for id in Set(oldLists.keys).subtracting(newLists.keys) {
      if let record = listRecords[id] { context.delete(record) }
    }
    for (id, list) in newLists where oldLists[id] != list {
      if let record = listRecords[id] {
        record.update(from: list)
      } else {
        context.insert(StoredListRecord(list))
      }
    }

    let metadataRecords = Dictionary(uniqueKeysWithValues: loaded.metadata.map { ($0.id, $0) })
    let liveMetadataIDs = Set(
      state.snips.map {
        StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: $0.id)
      } + state.lists.map {
        StoredLibraryMetadataRecord.identifier(kind: .list, domainID: $0.id)
      }
    )
    for record in loaded.metadata where !liveMetadataIDs.contains(record.id) {
      context.delete(record)
    }
    for snip in state.snips {
      let id = StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: snip.id)
      if let record = metadataRecords[id] {
        record.update(orderKey: snip.manualSortKey)
      } else {
        context.insert(
          StoredLibraryMetadataRecord(
            kind: .snip,
            domainID: snip.id,
            orderKey: snip.manualSortKey
          )
        )
      }
    }
    for list in state.lists {
      let id = StoredLibraryMetadataRecord.identifier(kind: .list, domainID: list.id)
      if let record = metadataRecords[id] {
        record.update(orderKey: list.sortKey, desiredName: list.desiredName)
      } else {
        context.insert(
          StoredLibraryMetadataRecord(
            kind: .list,
            domainID: list.id,
            orderKey: list.sortKey,
            desiredName: list.desiredName
          )
        )
      }
    }

    let oldAttachments = attachmentMap(loaded.state.snips)
    let newAttachments = attachmentMap(state.snips)
    let attachmentRecords = Dictionary(uniqueKeysWithValues: loaded.attachments.map { ($0.id, $0) })
    for id in Set(oldAttachments.keys).subtracting(newAttachments.keys) {
      if let record = attachmentRecords[id] { context.delete(record) }
    }
    for (id, attachment) in newAttachments where oldAttachments[id] != attachment {
      if let record = attachmentRecords[id] {
        record.update(from: attachment)
      } else {
        context.insert(StoredAttachmentRecord(attachment))
      }
    }

    let oldReferences = referenceMap(loaded.state.snips)
    let newReferences = referenceMap(state.snips)
    let referenceRecords = Dictionary(uniqueKeysWithValues: loaded.references.map { ($0.id, $0) })
    for id in Set(oldReferences.keys).subtracting(newReferences.keys) {
      if let record = referenceRecords[id] { context.delete(record) }
    }
    for (id, value) in newReferences where oldReferences[id] != value {
      if let record = referenceRecords[id] {
        record.update(position: value.position)
      } else {
        context.insert(
          StoredSnipAttachmentReference(
            snipID: value.snipID,
            attachmentID: value.attachmentID,
            position: value.position
          ))
      }
    }
  }

  private struct AttachmentReferenceValue: Equatable {
    let snipID: UUID
    let attachmentID: UUID
    let position: Int
  }

  private static func attachmentMap(_ snips: [Snip]) -> [UUID: SnipAttachment] {
    Dictionary(
      snips.flatMap(\.attachments).map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  private static func referenceMap(_ snips: [Snip]) -> [String: AttachmentReferenceValue] {
    Dictionary(
      uniqueKeysWithValues: snips.flatMap { snip in
        snip.attachments.enumerated().map { position, attachment in
          let value = AttachmentReferenceValue(
            snipID: snip.id,
            attachmentID: attachment.id,
            position: position
          )
          return (
            StoredSnipAttachmentReference.identifier(
              snipID: snip.id,
              attachmentID: attachment.id
            ), value
          )
        }
      })
  }
}

/// Throwaway: how often a load finds what the last load or save in this process left.
enum LoadProbe {
  nonisolated(unsafe) static var isOn = false
  nonisolated(unsafe) static var skipsEqualUpdates = false
  nonisolated(unsafe) private static var known: [String: SnipLibraryState] = [:]
  nonisolated(unsafe) private static var results: [Bool?] = []
  private static let lock = NSLock()

  static func take() -> [Bool?] {
    lock.lock(); defer { lock.unlock() }
    defer { results = [] }
    return results
  }
  private static func key(_ context: ModelContext) -> String {
    context.container.configurations.map { $0.url.path }.joined()
  }
  static func loaded(_ context: ModelContext, _ state: SnipLibraryState) {
    guard isOn else { return }
    lock.lock(); defer { lock.unlock() }
    let key = key(context)
    results.append(known[key].map { same($0, state) })
    known[key] = state
  }
  static func saved(_ context: ModelContext, _ state: SnipLibraryState) {
    guard isOn else { return }
    lock.lock(); defer { lock.unlock() }
    known[key(context)] = state
  }
  static func same(_ left: SnipLibraryState, _ right: SnipLibraryState) -> Bool {
    left.allSnips(sortMode: .manual) == right.allSnips(sortMode: .manual)
      && left.allLists() == right.allLists() && left.seenRequestIDs == right.seenRequestIDs
  }
}
