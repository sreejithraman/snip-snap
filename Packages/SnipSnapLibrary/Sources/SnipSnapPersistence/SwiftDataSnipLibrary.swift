import Darwin
import Foundation
import SnipSnapCore
import SwiftData
import UniformTypeIdentifiers

final class SnipStoreFileLock {
  private let descriptor: Int32
  private let backgroundActivity: SnipStoreBackgroundActivity?
  private let trace: RuntimeTrace.Span

  init(url: URL, runtimeTrace: RuntimeTrace = .live, wait: SnipStoreLockWait? = nil) throws {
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
      } else if let wait {
        try wait.lock(opened)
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
  /// A read of every record iCloud has accepted.
  case acceptedRead
  /// A full read answered by the last one, because the store has not changed.
  case reusedRead
  /// A full read that builds a SwiftData object for every row.
  case objectRead
  /// A check that every row in every table has its own ID.
  case rowCheck

  @TaskLocal static var observer: (@Sendable (SnipStoreUse) -> Void)?
}

/// A durable local snip library backed by record-based SwiftData storage.
public actor SwiftDataSnipLibrary: SnipLibrary {
  struct LoadedStore: Sendable {
    var state: SnipLibraryState
    let rows: StoredLibraryRows
    /// What the store's files held just before this read, or nil if this read can't be reused.
    var revision: StoreFileRevision?

    func adding(seenRequestIDs: Set<UUID>) -> LoadedStore {
      guard !seenRequestIDs.isSubset(of: state.seenRequestIDs) else { return self }
      var loaded = self
      loaded.state.seenRequestIDs.formUnion(seenRequestIDs)
      return loaded
    }
  }

  struct PreparedAttachments {
    var attachments: [SnipAttachment]
    var createdDirectories: [URL]
  }

  let lockURL: URL
  let attachmentRootURL: URL
  let attachmentCacheRootURL: URL
  let retirementMarkers: StoreRetirementMarkers
  private(set) var container: ModelContainer?
  var reader: StoredLibraryReader?
  let reuse: LibraryReadReuse?
  private let heldDeletes: HeldCloudDeletes
  let isAvailable: Bool
  let checksCloudEnrollment: Bool
  let afterMutationBeforeSave: @Sendable () throws -> Void
  let beforeImportCommit: @Sendable () async throws -> Void
  let diagnostics: AppDiagnosticRecorder
  private let metadataBackfillHook: @Sendable (LibraryMetadataBackfillPoint) throws -> Void
  var seenRequestIDs: Set<UUID>
  var knownAttachmentPaths: [UUID: String]
  var lastKnownState: SnipLibraryState
  /// Whether a full read has checked the store and added what a new or older store lacks.
  private var isPrepared = false

  deinit {
    SnipStoreContainerCleanup.release(&reader, then: &container)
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
    readCache: LibraryReadCache = LibraryReadCache(),
    heldDeletes: HeldCloudDeletes = HeldCloudDeletes(),
    afterMutationBeforeSave: @escaping @Sendable () throws -> Void = {},
    beforeImportCommit: @escaping @Sendable () async throws -> Void = {},
    resetRetiredTextNamespace: CloudSyncNamespaceKey? = nil,
    metadataBackfillHook: @escaping @Sendable (LibraryMetadataBackfillPoint) throws -> Void = { _ in },
    diagnostics: AppDiagnosticRecorder = .live
  ) throws {
    precondition(readsOnOpen || resetRetiredTextNamespace == nil, "The reset runs after the opening read")
    self.diagnostics = diagnostics
    self.metadataBackfillHook = metadataBackfillHook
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
    let reuse = LibraryReadReuse(cache: readCache, storeURL: storeURL)
    self.reuse = reuse
    self.heldDeletes = heldDeletes
    isAvailable = true
    self.afterMutationBeforeSave = afterMutationBeforeSave
    self.beforeImportCommit = beforeImportCommit
    seenRequestIDs = []
    knownAttachmentPaths = [:]
    lastKnownState = SnipLibraryState(snips: [], lists: [.inbox], seenRequestIDs: [])

    guard readsOnOpen else { return }
    var reader: StoredLibraryReader?
    let loaded = try Self.prepareStore(
      container: container, reader: &reader, reuse: reuse, lock: lock, diagnostics: diagnostics,
      metadataBackfillHook: metadataBackfillHook
    )
    self.reader = reader
    isPrepared = true
    if let resetRetiredTextNamespace {
      let context = Self.makeContext(container: container)
      try Self.resetRetiredTextSync(namespaceKey: resetRetiredTextNamespace, context: context)
      try lock.check()
      try context.save()
    }
    seenRequestIDs = loaded.state.seenRequestIDs
    lastKnownState = loaded.state
    knownAttachmentPaths = Dictionary(
      loaded.rows.attachments.map { ($0.id, $0.relativePath) },
      uniquingKeysWith: { first, _ in first }
    )
    // A pending delete toast may be the only reference to an attachment.
    // SavedSnipsSession prunes after that brief recovery window ends.
  }

  private static func prepareStore(
    container: ModelContainer,
    reader: inout StoredLibraryReader?,
    reuse: LibraryReadReuse?,
    lock: SnipStoreFileLock,
    diagnostics: AppDiagnosticRecorder,
    metadataBackfillHook: (LibraryMetadataBackfillPoint) throws -> Void
  ) throws -> LoadedStore {
    if let kept = reuse?.cache.read(at: reuse?.revision(), preparedOnly: true) {
      SnipStoreUse.observer?(.fullRead)
      SnipStoreUse.observer?(.reusedRead)
      return kept
    }
    func read() throws -> LoadedStore {
      try Self.read(
        container: container, reader: &reader, reuse: reuse, seenRequestIDs: [],
        diagnostics: diagnostics
      )
    }
    var loaded = try read()
    if loaded.rows.lists.isEmpty {
      guard loaded.rows.isEmpty else { throw SnipLibraryError.invalidStore }
      let context = makeContext(container: container)
      context.insert(StoredListRecord(.inbox))
      try lock.check()
      try context.save()
      loaded = try read()
    }
    let context = makeContext(container: container)
    if try backfillLibraryMetadata(loaded, context: context) {
      try metadataBackfillHook(.beforeSave)
      try lock.check()
      try context.save()
      try metadataBackfillHook(.afterSave)
      loaded = try read()
    }
    try validate(loaded.state)
    reuse?.cache.keep(loaded, isPrepared: true)
    return loaded
  }

  /// Reads the whole store under the caller's lock.
  private func readStore(
    container: ModelContainer,
    lock: SnipStoreFileLock
  ) throws -> LoadedStore {
    if isPrepared { return try readSaved(container: container) }
    let loaded = try Self.prepareStore(
      container: container, reader: &reader, reuse: reuse, lock: lock, diagnostics: diagnostics,
      metadataBackfillHook: metadataBackfillHook
    )
    isPrepared = true
    return loaded
  }

  /// Reads the saved library as it is. The caller holds the store lock.
  func readSaved(container: ModelContainer) throws -> LoadedStore {
    try Self.read(
      container: container, reader: &reader, reuse: reuse, seenRequestIDs: seenRequestIDs,
      diagnostics: diagnostics
    )
  }

  /// Reads and checks an existing store without adding what it lacks. Never makes a missing store.
  static func savedLibrary(
    at storeURL: URL
  ) throws -> (state: SnipLibraryState, pendingReviewFiles: [SnipAttachment]) {
    guard FileManager.default.fileExists(atPath: storeURL.path) else {
      throw SyncModePersistenceError.missingStore
    }
    var container: ModelContainer?
    var reader: StoredLibraryReader?
    defer { SnipStoreContainerCleanup.release(&reader, then: &container) }
    let lock = try SnipStoreFileLock(url: storeURL.appendingPathExtension("lock"))
    defer { withExtendedLifetime(lock) {} }
    container = try makeContainer(storeURL: storeURL)
    guard let saved = try container.map({
      (
        state: try read(container: $0, reader: &reader, seenRequestIDs: [], diagnostics: .live).state,
        pendingReviewFiles: try pendingRecoveryAttachments(context: makeContext(container: $0))
      )
    }) else { throw SnipLibraryError.storeUnavailable }
    try validate(saved.state)
    try lock.check()
    return saved
  }

  static func read(
    container: ModelContainer,
    reader: inout StoredLibraryReader?,
    reuse: LibraryReadReuse? = nil,
    seenRequestIDs: Set<UUID>,
    diagnostics: AppDiagnosticRecorder
  ) throws -> LoadedStore {
    // Taken first: a change that lands during the read then makes the next revision differ.
    let revision = reuse?.revision()
    if let kept = reuse?.cache.read(at: revision, preparedOnly: false) {
      SnipStoreUse.observer?(.fullRead)
      SnipStoreUse.observer?(.reusedRead)
      return kept.adding(seenRequestIDs: seenRequestIDs)
    }
    let rows: StoredLibraryRows
    do {
      let current = try reader ?? StoredLibraryReader(container: container)
      reader = current
      rows = try current.rows()
      SnipStoreUse.observer?(.fullRead)
    } catch SnipLibraryError.invalidStore {
      throw SnipLibraryError.invalidStore
    } catch {
      // SwiftData decides whether the store is readable. The next read tries a new reader.
      reader = nil
      diagnostics.record(
        .failure(operation: "library.fast_read", error: error, visibility: .background))
      if (try? StoredLibraryReader(container: container).rowDamage()) == .missingID {
        throw SnipLibraryError.invalidStore
      }
      return try load(context: makeContext(container: container), seenRequestIDs: seenRequestIDs)
    }
    let loaded = LoadedStore(
      state: try rows.state(seenRequestIDs: []), rows: rows, revision: revision
    )
    // Request IDs this library only remembers are not in the store, so they are not kept.
    reuse?.cache.keep(loaded, isPrepared: false)
    return loaded.adding(seenRequestIDs: seenRequestIDs)
  }

  private init(unavailableAt storeURL: URL) {
    diagnostics = .live
    metadataBackfillHook = { _ in }
    let attachmentRootURL = Self.attachmentRootURL(forStoreURL: storeURL)
    lockURL = storeURL.appendingPathExtension("lock")
    self.attachmentRootURL = attachmentRootURL
    attachmentCacheRootURL = attachmentRootURL
    retirementMarkers = StoreRetirementMarkers(storeURL: storeURL)
    container = nil
    reuse = nil
    heldDeletes = HeldCloudDeletes()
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
    let state = try readStore(container: container, lock: lock).state
    remember(state)
    return makeSnapshot(state: state, sortedBy: sortMode)
  }

  public func archive() async throws -> SnipLibraryArchive {
    guard let container, isAvailable else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let state = try readStore(container: container, lock: lock).state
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

  private var store: SnipLibraryStore { SnipLibraryStore(url: lockURL) }

  public func holdDeletes(of snipIDs: Set<UUID>, for undo: UUID) { heldDeletes.hold(snipIDs, for: undo) }

  public func releaseDeletes(for undo: UUID) -> Bool { heldDeletes.release(undo) }

  /// Snips whose deletes sync must not send yet.
  package func snipsWithHeldDeletes() -> Set<UUID> { heldDeletes.snipIDs(in: store) }

  nonisolated package func takeEndedUndoWait() -> Bool { heldDeletes.takeEndedWait() }

  /// Nothing here suspends. It is `async` because async callers would otherwise pick the protocol's
  /// default, which reads the library again for each step.
  public func performWithResult(
    sortedBy sortMode: SnipSortMode,
    onlyIn expectedStore: SnipLibraryStore?,
    retainingAttachments: SnipAttachmentRetention?,
    decide: @escaping SnipLibraryDecision
  ) async throws -> SnipLibraryCommandResult {
    // The files, not sync mode's store ID, which the original library shares with its first copy.
    let store = self.store
    guard expectedStore == nil || expectedStore == store else { throw SnipLibraryStoreReplaced() }
    var result: SnipLibraryCommandResult?
    var before: SnipLibrarySnapshot?
    let update = try change(
      sortedBy: sortMode,
      keepsRemovedDownloads: true,
      decide: { state in
        let current = makeSnapshot(state: state, sortedBy: sortMode)
        before = current
        return try decide(current)
      },
      afterSave: { update, prune in
        guard let before else { return }
        let change = SnipLibraryCommandResult(before: before, update: update, store: store)
        result = change
        guard change.didChange, let retainingAttachments else { return }
        prune(retainingAttachments(before))
      }
    )
    return result ?? SnipLibraryCommandResult(before: update.snapshot, store: store)
  }

  /// Reads the store, applies the command `decide` picks, and saves, all under one store lock.
  /// `afterSave` runs before the lock is released, and only when a command ran. The function it gets
  /// removes attachment files nothing uses, except those of the attachments it is given.
  /// `keepsRemovedDownloads` keeps a removed snip's downloaded files here for Undo.
  private func change(
    sortedBy sortMode: SnipSortMode,
    keepsRemovedDownloads: Bool = false,
    decide: (SnipLibraryState) throws -> SnipLibraryCommand?,
    afterSave: (SnipLibraryUpdate, (Set<UUID>) -> Void) -> Void = { _, _ in }
  ) throws -> SnipLibraryUpdate {
    guard let container, isAvailable else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let loaded = try readStore(container: container, lock: lock)
    try Self.validate(loaded.state)
    guard let command = try decide(loaded.state) else {
      remember(loaded.state)
      return SnipLibraryUpdate(
        snapshot: makeSnapshot(state: loaded.state, sortedBy: sortMode), outcome: .none
      )
    }
    // The read above refuses a missing ID in every other table a change uses.
    let context = try libraryContext(container: container, reading: [
      StoredLibraryMetadataRecord.self, StoredCloudStagedBatch.self,
      StoredCloudAttachmentPublication.self,
    ])
    try requireContentWritesAllowed(context: context)
    knownAttachmentPaths.merge(
      loaded.rows.attachments.map { ($0.id, $0.relativePath) },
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
          self.pruneAttachmentFiles(
            retaining: retainedIDs, snips: currentSnips, loaded: loaded, context: context)
        },
        prepareUndo: { deleted, currentSnips in
          try self.renewingFiles(
            of: deleted, in: currentSnips, context: context, createdFolders: &createdDirectories)
        }
      )
      for index in state.snips.indices where state.snips[index].origin == .agent {
        let snip = state.snips[index]
        state.snips[index].source = StoredSnipRecord.persistedSource(for: snip).decoded(origin: snip.origin)
      }
      if keepsRemovedDownloads {
        let removed = Set(loaded.state.snips.map(\.id)).subtracting(state.snips.map(\.id))
        if !removed.isEmpty {
          let kept = keepRemovedDownloads(from: loaded, to: state, context: context)
          createdDirectories += kept.created
          heldDeletes.save(needed: kept.snipsMissingFiles, removed: removed, in: store)
        }
      }
      let hasNewRequestIDs = !state.seenRequestIDs.isSubset(of: loaded.rows.requestIDs)
      if state.snips != loaded.state.snips || state.lists != loaded.state.lists
        || hasNewRequestIDs
      {
        try Self.applyChanges(from: loaded, to: state, context: context)
        try afterMutationBeforeSave()
        try lock.check()
        try save(context)
      }
    } catch {
      context.rollback()
      removeAttachmentDirectories(createdDirectories)
      throw error
    }
    remember(state)
    let update = SnipLibraryUpdate(
      snapshot: makeSnapshot(state: state, sortedBy: sortMode), outcome: outcome
    )
    afterSave(update) { retainedIDs in
      // No other writer can hold a new file here: the store lock covers the save and this sweep.
      guard (try? lock.check()) != nil else { return }
      pruneAttachmentFiles(
        retaining: retainedIDs, snips: state.snips, loaded: loaded, context: context)
    }
    return update
  }

  private func remember(_ state: SnipLibraryState) {
    seenRequestIDs = state.seenRequestIDs
    lastKnownState = state
    rememberAttachments(in: state)
  }

  /// `loaded` is the library before the change that led to `snips`.
  private func pruneAttachmentFiles(
    retaining retainedIDs: Set<UUID>, snips: [Snip], loaded: LoadedStore, context: ModelContext
  ) {
    // Reads leave out a review or file record without its text, and its file would look unused.
    let records = Set([
      Schema.entityName(for: StoredCloudRecoveryEvent.self),
      Schema.entityName(for: StoredAttachmentRecord.self),
    ])
    guard let container,
      (try? checkRows(container: container) {
        try $0.hasIncompleteRow(in: records, type: .stringAttributeType)
      }) == false,
      let recoveryFiles = try? Self.pendingRecoveryAttachments(context: context)
    else { return }
    // Sync keeps the record of an attachment whose merged snip hasn't arrived yet. A change only
    // removes records that a snip used, so these are still stored.
    let linkedIDs = Set(loaded.state.snips.flatMap(\.attachments).map(\.id))
    let unlinkedPaths = loaded.rows.attachments.filter { !linkedIDs.contains($0.id) }.map(\.relativePath)
    let attachments = snips.flatMap(\.attachments)
    let liveIDs = Set(attachments.map(\.id)).union(retainedIDs)
    let retainedPaths = Set(liveIDs.compactMap { knownAttachmentPaths[$0] })
      .union(retainedIDs.map { "\($0.uuidString)/" })
    Self.removeUnreferencedAttachmentDirectories(
      at: attachmentRootURL,
      keeping: retainedPaths.union(attachments.map(\.relativePath))
        .union(recoveryFiles.map(\.relativePath)).union(unlinkedPaths)
    )
    knownAttachmentPaths = knownAttachmentPaths.filter { liveIDs.contains($0.key) }
  }

  static func makeContext(container: ModelContainer) -> ModelContext {
    let context = ModelContext(container)
    context.autosaveEnabled = false
    return context
  }

  private static func makeContainer(storeURL: URL) throws -> ModelContainer {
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

  func makeSnapshot(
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

  func prepareAttachments(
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

  /// Reads through `context`, so changes it has not saved are included.
  static func load(
    context: ModelContext,
    seenRequestIDs: Set<UUID>
  ) throws -> LoadedStore {
    SnipStoreUse.observer?(.fullRead)
    SnipStoreUse.observer?(.objectRead)
    let rows = try StoredLibraryRows(context: context)
    return LoadedStore(state: try rows.state(seenRequestIDs: seenRequestIDs), rows: rows)
  }

  private static func backfillLibraryMetadata(
    _ loaded: LoadedStore,
    context: ModelContext
  ) throws -> Bool {
    var known = Set(loaded.rows.metadata.keys)
    var changed = false
    let listByID = try Dictionary(uniqueStoredRows: loaded.state.lists.map { ($0.id, $0) })
    for record in loaded.rows.lists {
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
    let snipByID = try Dictionary(uniqueStoredRows: loaded.state.snips.map { ($0.id, $0) })
    for record in loaded.rows.snips {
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

  /// Saves only what differs between the stored rows and `state`. Every record is fetched before
  /// anything changes, so later fetches never have to search unsaved records.
  static func applyChanges(
    from loaded: LoadedStore,
    to state: SnipLibraryState,
    context: ModelContext
  ) throws {
    let rows = loaded.rows

    let oldSnips = try Dictionary(uniqueStoredRows: loaded.state.snips.map { ($0.id, $0) })
    let newSnipIDs = Set(state.snips.map(\.id))
    let removedSnipIDs = Set(oldSnips.keys).subtracting(newSnipIDs)
    let changedSnips = state.snips.filter { oldSnips[$0.id] != $0 }
    let changedPins = changedSnips.filter { rows.pinnedAt[$0.id] != $0.pinnedAt }
    let changedDoneDates = changedSnips.filter { oldSnips[$0.id]?.doneAt != $0.doneAt }
    let snipRecords = try context.records(
      StoredSnipRecord.self,
      removedSnipIDs.union(changedSnips.map(\.id)),
      key: \.id
    ) { ids in #Predicate { ids.contains($0.id) } }
    let pinRecords = try context.records(
      StoredSnipPinRecord.self,
      removedSnipIDs.filter { rows.pinnedAt[$0] != nil }.union(changedPins.map(\.id)),
      key: \.id
    ) { ids in #Predicate { ids.contains($0.id) } }
    let doneRecords = try context.records(
      StoredSnipDoneRecord.self,
      removedSnipIDs.filter { rows.doneAt[$0] != nil }.union(changedDoneDates.map(\.id)),
      key: \.id
    ) { ids in #Predicate { ids.contains($0.id) } }

    let oldLists = try Dictionary(uniqueStoredRows: loaded.state.lists.map { ($0.id, $0) })
    let removedListIDs = Set(oldLists.keys).subtracting(state.lists.map(\.id))
    let changedLists = state.lists.filter { oldLists[$0.id] != $0 }
    let listRecords = try context.records(
      StoredListRecord.self,
      removedListIDs.union(changedLists.map(\.id)),
      key: \.id
    ) { ids in #Predicate { ids.contains($0.id) } }

    let metadata = MetadataChanges(from: rows.metadata, to: state)
    let metadataRecords = try context.records(
      StoredLibraryMetadataRecord.self,
      metadata.removedIDs.union(metadata.updated.keys),
      key: \.id
    ) { ids in #Predicate { ids.contains($0.id) } }

    let oldAttachments = attachmentMap(loaded.state.snips)
    let newAttachments = attachmentMap(state.snips)
    let removedAttachmentIDs = Set(oldAttachments.keys).subtracting(newAttachments.keys)
    let changedAttachments = newAttachments.values.filter { oldAttachments[$0.id] != $0 }
    let attachmentRecords = try context.records(
      StoredAttachmentRecord.self,
      removedAttachmentIDs.union(changedAttachments.map(\.id)),
      key: \.id
    ) { ids in #Predicate { ids.contains($0.id) } }

    let oldReferences = try referenceMap(loaded.state.snips)
    let newReferences = try referenceMap(state.snips)
    let removedReferenceIDs = Set(oldReferences.keys).subtracting(newReferences.keys)
    let changedReferences = newReferences.filter { oldReferences[$0.key] != $0.value }
    let referenceRecords = try context.records(
      StoredSnipAttachmentReference.self,
      removedReferenceIDs.union(changedReferences.keys),
      key: \.id
    ) { ids in #Predicate { ids.contains($0.id) } }

    for id in state.seenRequestIDs.subtracting(rows.requestIDs) {
      context.insert(StoredRequestRecord(id: id))
    }

    for id in removedSnipIDs {
      if let record = snipRecords[id] { context.delete(record) }
      if let record = pinRecords[id] { context.delete(record) }
      if let record = doneRecords[id] { context.delete(record) }
    }
    for snip in changedSnips {
      if let record = snipRecords[snip.id] {
        record.update(from: snip)
      } else {
        context.insert(StoredSnipRecord(snip))
      }
    }
    for snip in changedPins {
      switch (pinRecords[snip.id], snip.pinnedAt) {
      case (let record?, let pinnedAt?): record.pinnedAt = pinnedAt
      case (let record?, nil): context.delete(record)
      case (nil, let pinnedAt?): context.insert(StoredSnipPinRecord(id: snip.id, pinnedAt: pinnedAt))
      case (nil, nil): break
      }
    }
    for snip in changedDoneDates {
      switch (doneRecords[snip.id], snip.doneAt) {
      case (let record?, let doneAt?): record.doneAt = doneAt
      case (let record?, nil): context.delete(record)
      case (nil, let doneAt?): context.insert(StoredSnipDoneRecord(id: snip.id, doneAt: doneAt))
      case (nil, nil): break
      }
    }

    for id in removedListIDs {
      if let record = listRecords[id] { context.delete(record) }
    }
    for list in changedLists {
      if let record = listRecords[list.id] {
        record.update(from: list)
      } else {
        context.insert(StoredListRecord(list))
      }
    }

    for id in metadata.removedIDs {
      if let record = metadataRecords[id] { context.delete(record) }
    }
    for (id, value) in metadata.updated {
      metadataRecords[id]?.update(orderKey: value.orderKey, desiredName: value.desiredName)
    }
    for value in metadata.added {
      context.insert(
        StoredLibraryMetadataRecord(
          kind: value.kind,
          domainID: value.domainID,
          orderKey: value.orderKey,
          desiredName: value.desiredName
        )
      )
    }

    for id in removedAttachmentIDs {
      if let record = attachmentRecords[id] { context.delete(record) }
    }
    for attachment in changedAttachments {
      if let record = attachmentRecords[attachment.id] {
        record.update(from: attachment)
      } else {
        context.insert(StoredAttachmentRecord(attachment))
      }
    }

    for id in removedReferenceIDs {
      if let record = referenceRecords[id] { context.delete(record) }
    }
    for (id, value) in changedReferences {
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

  /// Compares with the stored rows, not the earlier state: a list with one snip that has no order
  /// record gets new keys for all its snips when it is read, before any command runs.
  private struct MetadataChanges {
    struct Value {
      let kind: StoredLibraryMetadataKind
      let domainID: UUID
      let orderKey: SnipOrderKey
      let desiredName: String?
    }

    private(set) var removedIDs: Set<String>
    private(set) var updated: [String: Value] = [:]
    private(set) var added: [Value] = []

    init(from stored: [String: StoredLibraryRows.MetadataRow], to state: SnipLibraryState) {
      removedIDs = Set(stored.keys)
      let values: [Value] = state.snips.map {
        Value(kind: .snip, domainID: $0.id, orderKey: $0.manualSortKey, desiredName: nil)
      } + state.lists.map {
        Value(kind: .list, domainID: $0.id, orderKey: $0.sortKey, desiredName: $0.desiredName)
      }
      for value in values {
        let id = StoredLibraryMetadataRecord.identifier(kind: value.kind, domainID: value.domainID)
        guard let current = stored[id] else {
          added.append(value)
          continue
        }
        removedIDs.remove(id)
        if current.orderKeyData != value.orderKey.data || current.desiredName != value.desiredName {
          updated[id] = value
        }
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

  private static func referenceMap(_ snips: [Snip]) throws -> [String: AttachmentReferenceValue] {
    try Dictionary(
      uniqueStoredRows: snips.flatMap { snip in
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
