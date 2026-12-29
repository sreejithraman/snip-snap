import Darwin
import Foundation
import SnipSnapCore

/// Lets one process at a time open the app. Released when it goes away.
package final class SnipCLILaunchClaim: Sendable {
  private let descriptor: Int32

  /// Returns nil while another process holds it.
  fileprivate init?(url: URL) throws {
    descriptor = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw SnipLibraryError.storeUnavailable }
    var result: Int32
    repeat { result = flock(descriptor, LOCK_EX | LOCK_NB) } while result != 0 && errno == EINTR
    guard result != 0 else { return }
    // Failing here still runs `deinit`, which closes the descriptor.
    guard errno == EWOULDBLOCK else { throw SnipLibraryError.storeUnavailable }
    return nil
  }

  deinit {
    if descriptor >= 0 { Darwin.close(descriptor) }
  }
}

/// Short-lived cross-process requests handled only by the running main app.
public actor SnipCLIRequestStore {
  public static let pendingNotificationName = Notification.Name("world.sree.snipsnap.cli-request-pending")

  private let paths: Paths
  private let now: @Sendable () -> Date
  private let readFile: @Sendable (URL) throws -> Data
  /// Without one, a held request lock blocks the caller until it is released.
  package nonisolated let lockWait: SnipStoreLockWait?
  private var processingPass = ProcessingPass.idle
  private var didExcludeRootFromBackup = false
  private var appSession = AppSession.none
  private var readinessRevision = UUID()
  private var receiptSweep = ReceiptSweep.notStarted
  /// When to next check each receipt this store must still remove or compact.
  private var expiringReceipts: [UUID: Date] = [:]

  public init(rootURL: URL) {
    paths = Paths(rootURL: rootURL)
    now = Date.init
    readFile = { try Data(contentsOf: $0) }
    lockWait = nil
  }

  package init(
    rootURL: URL, now: @escaping @Sendable () -> Date = Date.init,
    readFile: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) },
    lockWait: SnipStoreLockWait? = nil
  ) {
    paths = Paths(rootURL: rootURL)
    self.now = now
    self.readFile = readFile
    self.lockWait = lockWait
  }

  public func publishActiveScopeToken(_ token: String) throws {
    try withLock {
      if let appInstance = appSession.instance {
        guard !appSession.isEnded, try readAppInstance() == appInstance else {
          throw SnipCLIAppReadinessError.unavailable
        }
      }
      // Termination may cancel the lifecycle while this task waits for the lock.
      try Task.checkCancellation()
      try DurableFile.write(Data(token.utf8), to: paths.activeScopeURL)
      if let appInstance = appSession.instance {
        try DurableFile.write(try Self.encoder.encode(
          SnipCLIAppReadiness(instance: appInstance, scopeToken: token)
        ), to: paths.readinessURL)
      } else {
        try removeIfPresent(paths.readinessURL)
      }
    }
  }

  /// Called by the main app before initialization. Old launch markers cannot grant admission.
  public func beginAppSession(_ instance: SnipCLIAppInstance) throws {
    guard !appSession.isEnded else { throw SnipCLIAppReadinessError.unavailable }
    try withLock {
      try removeIfPresent(paths.readinessURL)
      try removeIfPresent(paths.activeScopeURL)
      try DurableFile.write(try Self.encoder.encode(instance), to: paths.appInstanceURL)
    }
    appSession = .active(instance)
  }

  public func endAppSession() throws {
    appSession = .ended(appSession.instance)
    try withLock {
      guard let appInstance = appSession.instance, try readAppInstance() == appInstance else { return }
      try removeIfPresent(paths.readinessURL)
      try removeIfPresent(paths.appInstanceURL)
      try DurableFile.syncDirectory(paths.root)
    }
  }

  public func appReadiness() throws -> SnipCLIAppReadiness? {
    try withLock { try readAppReadiness() }
  }

  /// The app that last began a session here. It may have crashed since. Nil when its record is damaged,
  /// so the next app can still launch and replace it.
  package func appInstance() throws -> SnipCLIAppInstance? {
    try withLock { try? readAppInstance() }
  }

  /// Reads it without the request lock, which another process can hold for long.
  public nonisolated static func lastAppInstance(rootURL: URL) -> SnipCLIAppInstance? {
    (try? Data(contentsOf: Paths(rootURL: rootURL).appInstanceURL))
      .flatMap { try? decoder.decode(SnipCLIAppInstance.self, from: $0) }
  }

  package func claimLaunch() throws -> SnipCLILaunchClaim? {
    try DurableFile.createDirectory(paths.root)
    return try SnipCLILaunchClaim(url: paths.launchLockURL)
  }

  /// A missing marker denies commands until the app publishes the active library.
  public func suspendActiveScope() throws {
    try withLock {
      if let appInstance = appSession.instance {
        guard !appSession.isEnded, try readAppInstance() == appInstance else { return }
      }
      readinessRevision = UUID()
      try removeIfPresent(paths.readinessURL)
      try removeIfPresent(paths.activeScopeURL)
      try DurableFile.syncDirectory(paths.root)
    }
  }

  public func beginReadinessCheck() throws -> UUID {
    try suspendActiveScope()
    return readinessRevision
  }

  /// A later suspension invalidates a check even when the library scope stays the same.
  public func publishActiveScopeToken(_ token: String, ifUnchangedSince revision: UUID) throws -> Bool {
    guard revision == readinessRevision, !appSession.isEnded else { return false }
    try publishActiveScopeToken(token)
    return true
  }

  public func activeScopeToken() throws -> String? {
    try withLock { try readScopeToken() }
  }

  public func enqueue(
    _ request: SnipCLIRequest, readiness: SnipCLIAppReadiness? = nil
  ) throws -> SnipCLIRequestState {
    try withLock {
      pruneExpiredFiles()
      guard request.scopeToken == (try readScopeToken()) else {
        throw SnipCLIRequestError.scopeChanged
      }
      if let readiness {
        guard try readAppReadiness() == readiness else {
          throw SnipCLIAppReadinessError.unavailable
        }
      }
      switch try storedRequest(
        request.requestID, readingReceipt: { try currentReceipt($0) }, shows: { _ in true }
      ) {
      case .completed(let receipt):
        guard receipt.visibleScopeToken == request.scopeToken else {
          throw SnipCLIRequestError.scopeChanged
        }
        guard receipt.matches(request) else { throw SnipCLIRequestError.conflictingRequestID }
        return .completed(receipt)
      case .processing(let existing, let processingURL):
        guard existing.scopeToken == request.scopeToken else {
          throw SnipCLIRequestError.scopeChanged
        }
        guard existing.fingerprint == request.fingerprint else {
          throw SnipCLIRequestError.conflictingRequestID
        }
        return processingState(existing, at: processingURL)
      case .pending(let existing, let pendingURL):
        guard existing.scopeToken == request.scopeToken else {
          throw SnipCLIRequestError.scopeChanged
        }
        guard existing.fingerprint == request.fingerprint else {
          throw SnipCLIRequestError.conflictingRequestID
        }
        if existing.expiresAt > now(), Self.processIsAlive(existing.clientPID) { return .pending }
        try FileManager.default.removeItem(at: pendingURL)
      case .missing:
        break
      }
      try DurableFile.write(try Self.encoder.encode(request), to: paths.pendingURL(request.requestID))
      return .pending
    }
  }

  public func pruneAbandoned() throws {
    try withLock { pruneExpiredFiles() }
  }

  package func waitForReceiptSweep() async {
    if case .running(let task) = receiptSweep { await task.value }
  }

  public func state(
    for requestID: UUID, waitingFor request: SnipCLIRequest? = nil
  ) throws -> SnipCLIRequestState {
    try withLock {
      let scopeToken = try readScopeToken()
      switch try storedRequest(
        requestID, readingReceipt: { try currentReceipt($0) },
        shows: { $0.visibleScopeToken == scopeToken }
      ) {
      case .completed(let receipt):
        return .completed(receipt)
      case .processing(let processing, let processingURL):
        guard processing.scopeToken == scopeToken
          || isAwaitedTransition(processing.requestID, processing.fingerprint,
                                 processing.scopeToken, request: request) else { return .missing }
        return processingState(processing, at: processingURL)
      case .pending(let pending, let pendingURL):
        guard pending.scopeToken == scopeToken else { return .missing }
        if pending.expiresAt > now(), Self.processIsAlive(pending.clientPID) { return .pending }
        try FileManager.default.removeItem(at: pendingURL)
        try DurableFile.syncDirectory(paths.pendingRootURL)
        return .missing
      case .missing:
        return .missing
      }
    }
  }

  /// Prevents a command that was never claimed by the app from running later. The waiting
  /// caller also gets its own transition's receipt when the transition moved its result to a
  /// library the app hasn't published yet, so it can report that the command ran.
  public func cancelPending(
    _ requestID: UUID, waitingFor request: SnipCLIRequest? = nil
  ) throws -> SnipCLIRequestState {
    try withLock {
      let scopeToken = try readScopeToken()
      switch try storedRequest(
        requestID, readingReceipt: { try currentReceipt($0) },
        shows: { receipt in
          receipt.visibleScopeToken == scopeToken
            || (receipt.visibleScopeToken != receipt.scopeToken
              && isAwaitedTransition(receipt.requestID, receipt.requestFingerprint,
                                     receipt.scopeToken, request: request))
        }
      ) {
      case .completed(let receipt):
        return .completed(receipt)
      case .processing(let processing, let processingURL):
        guard processing.scopeToken == scopeToken
          || isAwaitedTransition(processing.requestID, processing.fingerprint,
                                 processing.scopeToken, request: request) else { return .missing }
        return processingState(processing, at: processingURL)
      case .pending(let queued, let pendingURL):
        guard queued.scopeToken == scopeToken
          || (request?.action.allowsScopeTransition == true
            && queued.requestID == request?.requestID
            && queued.fingerprint == request?.fingerprint) else { return .missing }
        // Another caller can queue the same ID once this one's result is gone.
        if let request, queued != request { return .pending }
        try FileManager.default.removeItem(at: pendingURL)
        try DurableFile.syncDirectory(paths.pendingRootURL)
        return .missing
      case .missing:
        return .missing
      }
    }
  }

  /// Takes a sent request off the queue. Returns true only if it was still there, so no app has
  /// started on it and it can't run. Unlike `cancelPending`, this also counts work in a library
  /// that isn't active, and it throws when it can't tell.
  package func withdraw(_ request: SnipCLIRequest) throws -> Bool {
    try withLock {
      let requestID = request.requestID
      guard try Self.fileStatus(at: paths.receiptURL(requestID)) == nil,
        try Self.fileStatus(at: paths.processingURL(requestID)) == nil else { return false }
      let pendingURL = paths.pendingURL(requestID)
      guard try Self.fileStatus(at: pendingURL) != nil, try readRequest(at: pendingURL) == request
      else { return false }
      try FileManager.default.removeItem(at: pendingURL)
      try DurableFile.syncDirectory(paths.pendingRootURL)
      return true
    }
  }

  /// Whether any library has this request queued, started or finished.
  package func hasRecord(of requestID: UUID) throws -> Bool {
    try withLock {
      try [paths.pendingURL(requestID), paths.processingURL(requestID), paths.receiptURL(requestID)]
        .contains { try Self.fileStatus(at: $0) != nil }
    }
  }

  /// Remove read results and compact list write results after the CLI displays them.
  public func releaseReceipt(_ requestID: UUID) throws {
    try withLock {
      guard let receipt = try readReceipt(requestID),
            receipt.visibleScopeToken == (try readScopeToken()) else { return }
      switch receipt.action.receiptPolicy {
      case .transientRead:
        removeProcessingMarker(beside: receipt)
        try FileManager.default.removeItem(at: paths.receiptURL(requestID))
        try DurableFile.syncDirectory(paths.receiptsRootURL)
      case .listWrite:
        if receipt.hasListWritePayload {
          try DurableFile.write(try Self.encoder.encode(receipt.compacted()),
                                to: paths.receiptURL(requestID))
        }
      case .compactWrite: break
      }
    }
  }

  public func processPending(
    using receive: @MainActor @Sendable (SnipCLIRequest) async throws -> SnipCLIReceipt
  ) async {
    guard case .idle = processingPass else {
      processingPass = .scanning(rescanRequested: true)
      return
    }
    try? withLock { pruneExpiredFiles() }
    defer { processingPass = .idle }
    repeat {
      processingPass = .scanning(rescanRequested: false)
      for requestID in pendingRequestIDs() {
        guard let claimed = try? claim(requestID) else { continue }
        let (request, lease) = claimed
        switch await deliver(request, requestID: requestID, using: receive) {
        case .delivered: break
        case .deliveredBesideProcessingMarker, .uncertain: try? markUncertain(requestID)
        }
        withExtendedLifetime(lease) {}
      }
    } while processingPass == .scanning(rescanRequested: true)
  }

  private func deliver(
    _ request: SnipCLIRequest, requestID: UUID,
    using receive: @MainActor @Sendable (SnipCLIRequest) async throws -> SnipCLIReceipt
  ) async -> Delivery {
    let receipt: SnipCLIReceipt
    do {
      receipt = try await receive(request)
    } catch is SnipCLIOutcomeUncertain {
      return .uncertain
    } catch {
      receipt = SnipCLIReceipt(
        request: request, status: .failed, message: error.localizedDescription
      )
    }
    guard receipt.matches(request) else { return .uncertain }
    return finish(receipt, requestID: requestID)
  }

  private func claim(_ id: UUID) throws -> (SnipCLIRequest, SnipStoreFileLock)? {
    try withLock {
      let pending = paths.pendingURL(id)
      guard let request = try readRequest(at: pending) else { return nil }
      guard request.scopeToken == (try readScopeToken()) else { return nil }
      guard request.requestID == id, request.expiresAt > now(),
        Self.processIsAlive(request.clientPID) else {
        try FileManager.default.removeItem(at: pending)
        try DurableFile.syncDirectory(paths.pendingRootURL)
        return nil
      }
      try DurableFile.createDirectory(paths.processingRootURL)
      let processing = paths.processingURL(id)
      // The request may have been queued while its earlier attempt couldn't be seen.
      guard try Self.fileStatus(at: processing) == nil,
        try Self.fileStatus(at: paths.receiptURL(id)) == nil else {
        try FileManager.default.removeItem(at: pending)
        try DurableFile.syncDirectory(paths.pendingRootURL)
        return nil
      }
      let marker = ProcessingMarker(requestID: id, fingerprint: request.fingerprint,
                                    scopeToken: request.scopeToken,
                                    handlerPID: getpid())
      try DurableFile.write(try Self.encoder.encode(marker), to: processing)
      let lease = try SnipStoreFileLock(url: processing)
      try FileManager.default.removeItem(at: pending)
      try DurableFile.syncDirectory(paths.pendingRootURL)
      return (request, lease)
    }
  }

  private func finish(_ receipt: SnipCLIReceipt, requestID: UUID) -> Delivery {
    do {
      return try withLock {
        let stored: SnipCLIReceipt
        if case .extended = receipt.action {
          // Deliver actionable failures once. Release or retention cleanup removes
          // their user content along with the rest of the extended result.
          stored = receipt
        } else {
          stored = receipt.status == .success
            && receipt.action.receiptPolicy != .compactWrite ? receipt : receipt.compacted()
        }
        // The write can fail after the receipt has landed, so follow it either way.
        if Self.expires(stored) {
          expiringReceipts[requestID] = now().addingTimeInterval(Self.recoveryWindow)
        }
        do {
          try DurableFile.write(try Self.encoder.encode(stored), to: paths.receiptURL(requestID))
        } catch {
          return .uncertain
        }
        do {
          try FileManager.default.removeItem(at: paths.processingURL(requestID))
          try DurableFile.syncDirectory(paths.processingRootURL)
        } catch {
          return .deliveredBesideProcessingMarker
        }
        return .delivered
      }
    } catch {
      return .uncertain
    }
  }

  private func markUncertain(_ requestID: UUID) throws {
    try withLock {
      let url = paths.processingURL(requestID)
      guard let marker = try readProcessing(at: url) else { return }
      let uncertain = ProcessingMarker(requestID: marker.requestID,
                                       fingerprint: marker.fingerprint,
                                       scopeToken: marker.scopeToken, handlerPID: 0)
      try DurableFile.write(try Self.encoder.encode(uncertain), to: url)
    }
  }

  private func pendingRequestIDs() -> [UUID] {
    let files = (try? FileManager.default.contentsOfDirectory(
      at: paths.pendingRootURL,
      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
    )) ?? []
    return files.compactMap { file in
      guard file.pathExtension == "json",
        let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
        let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
        attributes.isRegularFile == true, attributes.isSymbolicLink != true
      else { return nil }
      return id
    }.sorted { $0.uuidString < $1.uuidString }
  }

  private func readRequest(at url: URL) throws -> SnipCLIRequest? {
    guard try Self.fileStatus(at: url) != nil else { return nil }
    return try Self.decoder.decode(SnipCLIRequest.self, from: readFile(url))
  }

  private func readProcessing(at url: URL) throws -> ProcessingMarker? {
    guard try Self.fileStatus(at: url) != nil else { return nil }
    return try Self.decoder.decode(ProcessingMarker.self, from: readFile(url))
  }

  private func processingState(_ marker: ProcessingMarker, at url: URL) -> SnipCLIRequestState {
    guard Self.processIsAlive(marker.handlerPID) else { return .uncertain }
    let descriptor = Darwin.open(url.path, O_RDONLY)
    guard descriptor >= 0 else { return .uncertain }
    defer { Darwin.close(descriptor) }
    if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
      flock(descriptor, LOCK_UN)
      return .uncertain
    }
    return errno == EWOULDBLOCK ? .processing : .uncertain
  }

  /// The original caller may follow its claimed transition while the active scope is
  /// suspended or replaced. Status by UUID alone still hides another scope's files.
  private func isAwaitedTransition(
    _ requestID: UUID, _ fingerprint: String, _ scopeToken: String?, request: SnipCLIRequest?
  ) -> Bool {
    guard let request, request.action.allowsScopeTransition else { return false }
    return requestID == request.requestID
      && fingerprint == request.fingerprint && scopeToken == request.scopeToken
  }

  private func storedRequest(
    _ id: UUID,
    readingReceipt readReceipt: (UUID) throws -> SnipCLIReceipt?,
    shows: (SnipCLIReceipt) -> Bool
  ) throws -> StoredRequest {
    let receipt = try readReceipt(id)
    if let receipt, shows(receipt) { return .completed(receipt) }
    let processingURL = paths.processingURL(id)
    if let processing = try readProcessing(at: processingURL),
      processing.fingerprint != receipt?.requestFingerprint {
      try Self.requireID(id, matches: processing.requestID)
      return .processing(processing, processingURL)
    }
    let pendingURL = paths.pendingURL(id)
    if let pending = try readRequest(at: pendingURL) {
      try Self.requireID(id, matches: pending.requestID)
      return .pending(pending, pendingURL)
    }
    return .missing
  }

  private func readReceipt(_ id: UUID) throws -> SnipCLIReceipt? {
    let url = paths.receiptURL(id)
    guard let status = try Self.fileStatus(at: url) else { return nil }
    guard status.isRegularFile else { throw Self.damaged("The receipt is not a regular file.") }
    let receipt = try Self.decoder.decode(SnipCLIReceipt.self, from: readFile(url))
    try Self.requireID(id, matches: receipt.requestID)
    return receipt
  }

  private static func requireID(_ id: UUID, matches storedID: UUID) throws {
    guard storedID == id else { throw damaged("The file belongs to another request.") }
  }

  private static func damaged(_ reason: String) -> DecodingError {
    .dataCorrupted(.init(codingPath: [], debugDescription: reason))
  }

  private func readScopeToken() throws -> String? {
    guard FileManager.default.fileExists(atPath: paths.activeScopeURL.path) else { return nil }
    return String(data: try readFile(paths.activeScopeURL), encoding: .utf8)
  }

  private func readAppInstance() throws -> SnipCLIAppInstance? {
    guard FileManager.default.fileExists(atPath: paths.appInstanceURL.path) else { return nil }
    return try Self.decoder.decode(SnipCLIAppInstance.self, from: readFile(paths.appInstanceURL))
  }

  private func readAppReadiness() throws -> SnipCLIAppReadiness? {
    guard FileManager.default.fileExists(atPath: paths.readinessURL.path) else { return nil }
    let ready = try Self.decoder.decode(SnipCLIAppReadiness.self, from: readFile(paths.readinessURL))
    guard ready.instance == (try readAppInstance()), ready.scopeToken == (try readScopeToken()) else {
      return nil
    }
    return ready
  }

  private func removeIfPresent(_ url: URL) throws {
    if FileManager.default.fileExists(atPath: url.path) {
      try FileManager.default.removeItem(at: url)
    }
  }

  /// Expires the receipt first if it is due, whether or not the app has cleaned up yet.
  private func currentReceipt(_ id: UUID) throws -> SnipCLIReceipt? {
    if try expireReceipt(at: paths.receiptURL(id)) == .removed {
      try DurableFile.syncDirectory(paths.receiptsRootURL)
      return nil
    }
    return try readReceipt(id)
  }

  /// Finishing a request can leave its processing marker beside the durable receipt,
  /// where the receipt hides it. A read receipt takes that marker along when it goes,
  /// so the marker cannot report the delivered read as uncertain afterward. The read
  /// receipt holds library data, so it goes even if the marker stays.
  private func removeProcessingMarker(beside receipt: SnipCLIReceipt) {
    let url = paths.processingURL(receipt.requestID)
    guard let marker = try? readProcessing(at: url),
      marker.fingerprint == receipt.requestFingerprint else { return }
    try? FileManager.default.removeItem(at: url)
    try? DurableFile.syncDirectory(paths.processingRootURL)
  }

  private func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
    try DurableFile.createDirectory(paths.root)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.root.path)
    if !didExcludeRootFromBackup {
      try DurableFile.excludeFromBackup(paths.root)
      didExcludeRootFromBackup = true
    }
    let lock = try SnipStoreFileLock(url: paths.lockURL, wait: lockWait)
    defer { withExtendedLifetime(lock) {} }
    return try operation()
  }

  package static func processIsAlive(_ pid: Int32) -> Bool {
    pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
  }

  private enum AppSession {
    /// A CLI process, or the app before it begins its session.
    case none
    case active(SnipCLIAppInstance)
    /// Holds the instance whose session ended, or nil when no session began.
    case ended(SnipCLIAppInstance?)

    var instance: SnipCLIAppInstance? {
      switch self {
      case .none: nil
      case .active(let instance): instance
      case .ended(let instance): instance
      }
    }

    var isEnded: Bool {
      if case .ended = self { true } else { false }
    }
  }

  private enum ProcessingPass: Equatable {
    case idle
    case scanning(rescanRequested: Bool)
  }

  /// The app reads the receipts left by earlier launches once, then follows only its own.
  private enum ReceiptSweep {
    case notStarted
    case running(Task<Void, Never>)
    case finished
  }

  private enum ReceiptExpiry: Equatable {
    case removed
    /// Kept for good, or already gone.
    case settled
    /// Still in its recovery window.
    case waiting(until: Date)
  }

  /// How a claimed request's marker files end up after delivery.
  private enum Delivery {
    /// The receipt is written and the processing marker removed.
    case delivered
    /// The receipt is durable, but removing the processing marker or syncing its
    /// directory failed, so the marker may remain. A read receipt removes it when the
    /// read is released or expires.
    case deliveredBesideProcessingMarker
    /// No durable receipt, so the outcome is unknown.
    case uncertain
  }

  /// A request's marker files in reader precedence: a shown receipt wins over a processing
  /// marker left beside it, and a processing marker wins over a pending request. A receipt
  /// hidden from this scope still hides its own leftover marker: a scope transition stores
  /// its receipt for the destination, and readers here must not report it as uncertain.
  private enum StoredRequest {
    case completed(SnipCLIReceipt)
    case processing(ProcessingMarker, URL)
    case pending(SnipCLIRequest, URL)
    case missing
  }

  private struct ProcessingMarker: Codable {
    let requestID: UUID
    let fingerprint: String
    let scopeToken: String?
    let handlerPID: Int32
  }

  private func pruneExpiredFiles() {
    prunePendingRequests()
    if appSession.instance != nil {
      startReceiptSweepIfNeeded()
      expireTrackedReceipts()
    } else if !isAppRunning() {
      expireAllReceipts()
    }
  }

  private func prunePendingRequests() {
    guard let files = try? FileManager.default.contentsOfDirectory(
      at: paths.pendingRootURL, includingPropertiesForKeys: [.isRegularFileKey]
    ) else { return }
    var removed = false
    for file in files where file.pathExtension == "json" {
      guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey]),
        values.isRegularFile == true else { continue }
      let request = try? readRequest(at: file)
      if let request, request.expiresAt > now(), Self.processIsAlive(request.clientPID) { continue }
      if (try? FileManager.default.removeItem(at: file)) != nil { removed = true }
    }
    if removed { try? DurableFile.syncDirectory(paths.pendingRootURL) }
  }

  /// A running app expires receipts itself, so its CLI clients never scan the folder.
  private func isAppRunning() -> Bool {
    guard let instance = try? readAppInstance() else { return false }
    return Self.processIsAlive(instance.pid)
  }

  /// Reads without the request lock: receipts are replaced atomically, and expiring one
  /// reads it again under the lock.
  private func startReceiptSweepIfNeeded() {
    guard case .notStarted = receiptSweep else { return }
    let directory = paths.receiptsRootURL
    let read = readFile
    receiptSweep = .running(Task {
      let found = await Task.detached(priority: .utility) {
        Self.expiringReceipts(in: directory, readFile: read)
      }.value
      finishReceiptSweep(found)
    })
  }

  private func finishReceiptSweep(_ found: Set<UUID>?) {
    guard let found else {
      receiptSweep = .notStarted
      return
    }
    receiptSweep = .finished
    for id in found { expiringReceipts[id] = .distantPast }
    if !found.isEmpty { try? withLock { expireTrackedReceipts() } }
  }

  /// Returns nil when the folder can't be read, so a later prune tries again.
  private static func expiringReceipts(
    in directory: URL, readFile: (URL) throws -> Data
  ) -> Set<UUID>? {
    let files: [URL]
    do {
      guard try fileStatus(at: directory) != nil else { return [] }
      files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    } catch {
      return nil
    }
    return Set(files.compactMap { file -> UUID? in
      guard file.pathExtension == "json",
        let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { return nil }
      return autoreleasepool { () -> UUID? in
        do {
          guard let status = try fileStatus(at: file), status.isRegularFile else { return nil }
        } catch {
          return id
        }
        guard let data = try? readFile(file) else { return id }
        guard let receipt = try? decoder.decode(SnipCLIReceipt.self, from: data) else { return nil }
        return expires(receipt) ? id : nil
      }
    })
  }

  private func expireTrackedReceipts() {
    var removed = false
    for (id, checkDate) in expiringReceipts where checkDate <= now() {
      switch try? expireReceipt(at: paths.receiptURL(id)) {
      case .removed:
        removed = true
        expiringReceipts[id] = nil
      case .settled: expiringReceipts[id] = nil
      case .waiting(let date): expiringReceipts[id] = date
      case nil: break  // Try again on the next prune.
      }
    }
    if removed { try? DurableFile.syncDirectory(paths.receiptsRootURL) }
  }

  private func expireAllReceipts() {
    guard let files = try? FileManager.default.contentsOfDirectory(
      at: paths.receiptsRootURL,
      includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey]
    ) else { return }
    var removed = false
    for file in files where file.pathExtension == "json" {
      if (try? expireReceipt(at: file)) == .removed { removed = true }
    }
    if removed { try? DurableFile.syncDirectory(paths.receiptsRootURL) }
  }

  /// Write receipts and uncertain markers stay so an old request ID cannot
  /// silently run a mutation twice. Read results carry library data and expire.
  private func expireReceipt(at file: URL) throws -> ReceiptExpiry {
    guard let status = try Self.fileStatus(at: file), status.isRegularFile else { return .settled }
    let expiry = status.modified.addingTimeInterval(Self.recoveryWindow)
    guard expiry < now() else { return .waiting(until: expiry) }
    let data = try readFile(file)
    guard let receipt = try? Self.decoder.decode(SnipCLIReceipt.self, from: data),
      receipt.requestID == UUID(uuidString: file.deletingPathExtension().lastPathComponent)
    else { return .settled }
    if receipt.action.receiptPolicy == .transientRead {
      removeProcessingMarker(beside: receipt)
      try FileManager.default.removeItem(at: file)
      return .removed
    }
    if receipt.hasListWritePayload {
      try DurableFile.write(try Self.encoder.encode(receipt.compacted()), to: file)
    }
    return .settled
  }

  /// Returns nil only when nothing is there. Throws when it can't tell.
  private static func fileStatus(at url: URL) throws -> (isRegularFile: Bool, modified: Date)? {
    var status = stat()
    guard lstat(url.path, &status) == 0 else {
      let error = errno
      if error == ENOENT, !isBrokenLink(url.deletingLastPathComponent()) { return nil }
      throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
    }
    let modified = status.st_mtimespec
    return (
      status.st_mode & S_IFMT == S_IFREG,
      Date(timeIntervalSince1970: TimeInterval(modified.tv_sec) + TimeInterval(modified.tv_nsec) / 1e9)
    )
  }

  /// A folder that links to a missing place, such as an unmounted disk, hides its files.
  private static func isBrokenLink(_ folder: URL) -> Bool {
    var status = stat()
    return lstat(folder.path, &status) == 0 && stat(folder.path, &status) != 0
  }

  private static let recoveryWindow: TimeInterval = 60 * 60

  private static func expires(_ receipt: SnipCLIReceipt) -> Bool {
    receipt.action.receiptPolicy == .transientRead || receipt.hasListWritePayload
  }

  private struct Paths: Sendable {
    let rootURL: URL
    var root: URL { rootURL.appendingPathComponent("Agent/Commands", isDirectory: true) }
    var pendingRootURL: URL { root.appendingPathComponent("Pending", isDirectory: true) }
    var processingRootURL: URL { root.appendingPathComponent("Processing", isDirectory: true) }
    var receiptsRootURL: URL { root.appendingPathComponent("Receipts", isDirectory: true) }
    var lockURL: URL { root.appendingPathComponent("requests.lock") }
    var launchLockURL: URL { root.appendingPathComponent("launch.lock") }
    var activeScopeURL: URL { root.appendingPathComponent("active-scope") }
    var appInstanceURL: URL { root.appendingPathComponent("app-instance.json") }
    var readinessURL: URL { root.appendingPathComponent("ready-app.json") }
    func pendingURL(_ id: UUID) -> URL {
      pendingRootURL.appendingPathComponent("\(id.uuidString).json")
    }
    func processingURL(_ id: UUID) -> URL {
      processingRootURL.appendingPathComponent("\(id.uuidString).json")
    }
    func receiptURL(_ id: UUID) -> URL {
      receiptsRootURL.appendingPathComponent("\(id.uuidString).json")
    }
  }

  private static var encoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(date.timeIntervalSinceReferenceDate)
    }
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }

  private static var decoder: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      return Date(timeIntervalSinceReferenceDate: try container.decode(Double.self))
    }
    return decoder
  }
}
