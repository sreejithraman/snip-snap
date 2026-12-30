import Foundation
import CloudKit
import SnipSnapCore
@testable import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

final class CloudCollectionCoordinatorTests: XCTestCase {
  @MainActor
  func testLaunchAndForegroundHooksUseTheSameSyncPath() async {
    let calls = LifecycleCallCounter()
    let hooks = SnipSnapCloudLifecycleHooks {
      await calls.record()
    }

    await hooks.run()
    await hooks.run()

    let count = await calls.value()
    XCTAssertEqual(count, 2)
  }

  @MainActor
  func testLifecycleHooksRunOneTrailingSyncWhenTriggeredDuringSync() async {
    let calls = PausingLifecycleCallCounter()
    let hooks = SnipSnapCloudLifecycleHooks {
      await calls.run()
    }

    let first = Task { await hooks.run() }
    await calls.waitUntilFirstCallStarts()
    await hooks.run()
    await calls.releaseFirstCall()
    await first.value

    let count = await calls.value()
    XCTAssertEqual(count, 2)
  }

  func testFreshDescriptorsUseRandomGenerationsAndDistinctZoneNames() {
    let first = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let second = CloudCollectionDescriptor.fresh(ownerName: "owner")

    XCTAssertNotEqual(first.generation, second.generation)
    XCTAssertTrue(first.zones.isDisjoint(with: second.zones))
    XCTAssertEqual(Set(first.zones.map(\.ownerName)), ["owner"])
  }

  func testControlRecordCodecRoundTripsGenerationAndBothActiveZones() throws {
    let value = descriptor(
      generation: "12121212-1212-1212-1212-121212121212",
      metadata: "codec-metadata",
      payload: "codec-payload"
    )
    let controlID = CloudRecordID(
      zone: CloudZoneID(name: "control", ownerName: "owner"),
      name: "active-collection"
    )

    let record = try CloudCollectionControlCodec.record(
      value,
      id: controlID,
      replacing: nil
    )
    let decoded = try CloudCollectionControlCodec.decode(record, expectedID: controlID)

    XCTAssertEqual(decoded.descriptor, value)
    XCTAssertFalse(decoded.version.isEmpty)
    XCTAssertEqual(record.recordType, "SnipSnapCollectionControl")
    XCTAssertEqual(record["schemaVersion"] as? Int64, 1)
    XCTAssertNil(record["text"])
  }

  func testControlUpdatesKeepUnknownOrdinaryFieldsWithoutDowngradingFutureVersion() throws {
    let original = descriptor(
      generation: "24242424-2424-2424-2424-242424242424",
      metadata: "control-metadata",
      payload: "control-payload"
    )
    let replacement = descriptor(
      generation: "25252525-2525-2525-2525-252525252525",
      metadata: "next-metadata",
      payload: "next-payload"
    )
    let controlID = CloudRecordID(
      zone: CloudZoneID(name: "control", ownerName: "owner"),
      name: "active-collection"
    )
    let future = try CloudCollectionControlCodec.record(
      original,
      id: controlID,
      replacing: nil
    )
    future["schemaVersion"] = Int64(7)
    future["futureRouting"] = "keep ordinary"

    let decoded = try CloudCollectionControlCodec.decode(future, expectedID: controlID)
    let edited = try CloudCollectionControlCodec.record(
      replacement,
      id: controlID,
      replacing: decoded.version
    )

    XCTAssertEqual(edited["generation"] as? String, replacement.generation.uuidString.lowercased())
    XCTAssertEqual(edited["futureRouting"] as? String, "keep ordinary")
    XCTAssertEqual(edited["schemaVersion"] as? Int64, 7)
  }

  func testProductionAssemblyUsesOneFixedControlRecord() {
    XCTAssertEqual(
      CloudCollectionAssembly.productionControlID,
      CloudRecordID(
        zone: CloudZoneID(name: "SnipSnapControl", ownerName: CKCurrentUserDefaultName),
        name: "active-collection"
      )
    )
  }

  func testMissingControlRecordOrZoneMeansSyncHasNotBeenEnabled() {
    XCTAssertTrue(CloudKitCollectionControlTransport.isMissingControl(.unknownItem))
    XCTAssertTrue(CloudKitCollectionControlTransport.isMissingControl(.zoneNotFound))
    XCTAssertFalse(CloudKitCollectionControlTransport.isMissingControl(.networkFailure))
  }

  func testCloudKitRetryPolicySeparatesTransientAndPermanentSetupFailures() {
    XCTAssertTrue(CloudKitRetryPolicy.isTransient(.networkUnavailable))
    XCTAssertTrue(CloudKitRetryPolicy.isTransient(.serviceUnavailable))
    XCTAssertTrue(CloudKitRetryPolicy.isTransient(.serverResponseLost))
    XCTAssertFalse(CloudKitRetryPolicy.isTransient(.accountTemporarilyUnavailable))
    XCTAssertFalse(CloudKitRetryPolicy.isTransient(.operationCancelled))
    XCTAssertFalse(CloudKitRetryPolicy.isTransient(.notAuthenticated))
    XCTAssertFalse(CloudKitRetryPolicy.isTransient(.permissionFailure))
    XCTAssertFalse(CloudKitRetryPolicy.isTransient(.quotaExceeded))
  }

  func testCloudKitRetryPolicyHonorsServerRetryDelay() {
    let error = CKError(
      .requestRateLimited,
      userInfo: [CKErrorRetryAfterKey: NSNumber(value: 7.5)]
    )

    XCTAssertEqual(CloudKitRetryPolicy.delay(after: error, attempt: 1), .milliseconds(7_500))
    XCTAssertEqual(CloudKitRetryPolicy.delay(after: error, attempt: 3), .milliseconds(7_500))
  }

  func testCollectionErrorsHaveUserFacingMessages() {
    XCTAssertEqual(
      CloudCollectionError.noActiveCollection.errorDescription,
      "iCloud sync has no active library."
    )
    XCTAssertEqual(
      CloudCollectionError.invalidDescriptor.errorDescription,
      "This iCloud library can’t be used for sync."
    )
  }

  func testSyncDeletesZonesThatAnEarlierAttemptStaged() async throws {
    let unused = descriptor(
      generation: "32323232-3232-3232-3232-323232323232",
      metadata: "staged-unused-metadata",
      payload: "staged-unused-payload"
    )
    let active = descriptor(
      generation: "33333333-3333-3333-3333-333333333334",
      metadata: "staged-active-metadata",
      payload: "staged-active-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(active)
    let local = TestCloudCollectionLocalStore(active: namespace(active), hasSyncedBefore: true)
    await local.stageCleanup(unused.zones.union(active.zones))
    await server.createZones(unused.zones.union(active.zones))
    let coordinator = makeCollectionCoordinator(
      local: local, transport: transport, driver: TestCloudCollectionSyncDriver(),
      makeDescriptor: { active }
    )

    let status = try await coordinator.scheduleSynchronization()
    let cleanup = await local.state().cleanupZones
    let unusedMetadataRemains = await server.hasZone(unused.metadataZone)
    let unusedPayloadRemains = await server.hasZone(unused.payloadZone)
    let activeMetadataExists = await server.hasZone(active.metadataZone)
    let activePayloadExists = await server.hasZone(active.payloadZone)

    XCTAssertEqual(status, .scheduled(namespace(active)))
    XCTAssertTrue(cleanup.isEmpty)
    XCTAssertFalse(unusedMetadataRemains)
    XCTAssertFalse(unusedPayloadRemains)
    XCTAssertTrue(activeMetadataExists)
    XCTAssertTrue(activePayloadExists)
  }

  func testReservedControlZoneIsRejectedAndNeverDeleted() async throws {
    let controlZone = CloudZoneID(name: "control", ownerName: "owner")
    let invalid = CloudCollectionDescriptor(
      generation: UUID(),
      metadataZone: controlZone,
      payloadZone: CloudZoneID(name: "payload", ownerName: "owner")
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(invalid)
    let local = TestCloudCollectionLocalStore(active: namespace(invalid), hasSyncedBefore: true)
    await local.stageCleanup([controlZone])
    let coordinator = CloudCollectionCoordinator(
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      localStore: local,
      transport: transport,
      syncDriver: TestCloudCollectionSyncDriver(),
      makeDescriptor: { invalid },
      reservedZones: [controlZone]
    )

    do {
      _ = try await coordinator.synchronize()
      XCTFail("Expected a control-zone descriptor to be rejected")
    } catch {
      XCTAssertEqual(error as? CloudCollectionError, .invalidDescriptor)
    }

    let controlZoneExists = await server.hasZone(controlZone)
    let events = await transport.events()
    XCTAssertTrue(controlZoneExists)
    XCTAssertFalse(events.contains(.deletedZones([controlZone])))
  }

  func testCollectionStateFileStaysReadableAcrossBuilds() async throws {
    let newRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudCollectionStateNew-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: newRoot) }
    _ = try SwiftDataCloudCollectionLocalStore(rootURL: newRoot)
    let newFile = try String(contentsOf: collectionStateURL(at: newRoot), encoding: .utf8)
    XCTAssertEqual(newFile, #"{"cleanupZones":[],"hasSyncedBefore":false,"version":1}"#)

    let zone = CloudZoneID(name: "legacy-cleanup", ownerName: "owner")
    // Builds before this one wrote no deletion state, `none`, or the `pending` and `completed`
    // marks of an unfinished Delete Synced Content.
    let legacyFiles = [
      #"{"cleanupZones":[{"name":"legacy-cleanup","ownerName":"owner"}],"hasSyncedBefore":true,"version":1}"#,
      #"{"cleanupZones":[{"name":"legacy-cleanup","ownerName":"owner"}],"deletionState":"none","hasSyncedBefore":true,"version":1}"#,
      #"{"cleanupZones":[{"name":"legacy-cleanup","ownerName":"owner"}],"deletionState":"pending","hasSyncedBefore":true,"version":1}"#,
      #"{"cleanupZones":[{"name":"legacy-cleanup","ownerName":"owner"}],"deletionState":"completed","hasSyncedBefore":true,"version":1}"#,
    ]
    for legacyFile in legacyFiles {
      let legacyRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudCollectionStateLegacy-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: legacyRoot) }
      try FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
      try Data(legacyFile.utf8).write(to: collectionStateURL(at: legacyRoot))
      let legacy = try SwiftDataCloudCollectionLocalStore(rootURL: legacyRoot)
      let opened = try await legacy.state()
      XCTAssertEqual(opened.cleanupZones, [zone], legacyFile)
      XCTAssertTrue(opened.hasSyncedBefore, legacyFile)
      try await legacy.finishCleanup([zone])
      let rewritten = try Data(contentsOf: collectionStateURL(at: legacyRoot))
      let decoded = try JSONDecoder().decode(CollectionStateFile.self, from: rewritten)
      let object = try JSONSerialization.jsonObject(with: rewritten)
      let keys = try XCTUnwrap(object as? [String: Any]).keys
      XCTAssertEqual(decoded.version, 1, legacyFile)
      XCTAssertTrue(decoded.hasSyncedBefore, legacyFile)
      XCTAssertTrue(decoded.cleanupZones.isEmpty, legacyFile)
      XCTAssertNil(decoded.encryptedDataReset, legacyFile)
      XCTAssertNil(decoded.deletionState, legacyFile)
      XCTAssertTrue(Set(keys).isSubset(of: CollectionStateFile.keys), legacyFile)
    }
  }

  func testDamagedCollectionStateStartsFresh() async throws {
    let fresh = #"{"cleanupZones":[],"hasSyncedBefore":false,"version":1}"#
    let damaged = [
      "broken",
      #"{"cleanupZones":[{"name":"staged","ownerName":"owner"}],"version":1}"#,
      #"{"cleanupZones":"staged","hasSyncedBefore":true,"version":1}"#,
      #"{"cleanupZones":[],"hasSyncedBefore":false}"#,
    ]
    for contents in damaged {
      let root = temporaryRoot("CloudCollectionStateDamaged")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try Data(contents.utf8).write(to: collectionStateURL(at: root))

      let local = try SwiftDataCloudCollectionLocalStore(rootURL: root)

      let opened = try await local.state()
      XCTAssertEqual(opened.cleanupZones, [], contents)
      XCTAssertEqual(try String(contentsOf: collectionStateURL(at: root), encoding: .utf8), fresh, contents)
    }
  }

  func testCollectionStateFromANewerBuildIsLeftAlone() throws {
    let root = temporaryRoot("CloudCollectionStateNewer")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let newer = Data(#"{"cleanupZones":"a newer shape","version":2}"#.utf8)
    try newer.write(to: collectionStateURL(at: root))

    XCTAssertThrowsError(try SwiftDataCloudCollectionLocalStore(rootURL: root)) {
      XCTAssertEqual($0 as? CloudCollectionLocalStoreError, .invalidState)
    }
    XCTAssertEqual(try Data(contentsOf: collectionStateURL(at: root)), newer)
  }

  func testCollectionStateThatIsNotARegularFileIsLeftAlone() throws {
    let directoryRoot = temporaryRoot("CloudCollectionStateDirectory")
    try FileManager.default.createDirectory(
      at: collectionStateURL(at: directoryRoot), withIntermediateDirectories: true
    )
    XCTAssertThrowsError(try SwiftDataCloudCollectionLocalStore(rootURL: directoryRoot)) {
      XCTAssertEqual($0 as? CloudCollectionLocalStoreError, .invalidState)
    }
    var isDirectory: ObjCBool = false
    XCTAssertTrue(FileManager.default.fileExists(
      atPath: collectionStateURL(at: directoryRoot).path, isDirectory: &isDirectory
    ))
    XCTAssertTrue(isDirectory.boolValue)

    let linkRoot = temporaryRoot("CloudCollectionStateLink")
    try FileManager.default.createDirectory(at: linkRoot, withIntermediateDirectories: true)
    let target = linkRoot.appendingPathComponent("elsewhere.json")
    try Data("broken".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: collectionStateURL(at: linkRoot), withDestinationURL: target)
    XCTAssertThrowsError(try SwiftDataCloudCollectionLocalStore(rootURL: linkRoot)) {
      XCTAssertEqual($0 as? CloudCollectionLocalStoreError, .invalidState)
    }
    XCTAssertEqual(try Data(contentsOf: target), Data("broken".utf8))
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: collectionStateURL(at: linkRoot).path),
      target.path
    )

    try FileManager.default.removeItem(at: target)
    XCTAssertThrowsError(try SwiftDataCloudCollectionLocalStore(rootURL: linkRoot)) {
      XCTAssertEqual($0 as? CloudCollectionLocalStoreError, .invalidState, "A dangling symlink")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: collectionStateURL(at: linkRoot).path),
      target.path
    )
  }

  /// A fresh temporary folder named after `prefix`, removed when the test ends.
  func temporaryRoot(_ prefix: String) -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    return root
  }

  /// A lifecycle in the private scope of `account-a` whose record transports all share `server`.
  func makeLifecycle(
    at rootURL: URL,
    source: any SnipLibrary,
    syncModeStore: SnipSyncModeStore? = nil,
    control: any CloudCollectionControlTransport,
    server: FakeCloudServer,
    makeDescriptor: @escaping CloudCollectionCoordinator.DescriptorFactory
  ) -> SnipSnapICloudSyncLifecycle {
    SnipSnapICloudSyncLifecycle(
      rootURL: rootURL,
      sourceLibrary: source,
      syncModeStore: syncModeStore,
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      controlTransport: control,
      makeRecordTransport: { context in
        FakeCloudRecordTransport(server: server, namespace: context.namespace)
      },
      makeDescriptor: makeDescriptor
    )
  }

  func makeCollectionCoordinator(
    local: any CloudCollectionLocalStore,
    transport: FakeCloudControlTransport,
    driver: TestCloudCollectionSyncDriver,
    makeDescriptor: @escaping CloudCollectionCoordinator.DescriptorFactory
  ) -> CloudCollectionCoordinator {
    CloudCollectionCoordinator(
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      localStore: local,
      transport: transport,
      syncDriver: driver,
      makeDescriptor: makeDescriptor
    )
  }

  func reopenedCollectionStore(at root: URL) throws -> SwiftDataCloudCollectionLocalStore {
    try SwiftDataCloudCollectionLocalStore(
      rootURL: root,
      persistence: SwiftDataSyncModePersistence(rootURL: root)
    )
  }

  func collectionStateURL(at root: URL) -> URL {
    root.appendingPathComponent("cloud-collection-state.json", isDirectory: false)
  }

  func descriptor(
    generation: String,
    metadata: String,
    payload: String
  ) -> CloudCollectionDescriptor {
    CloudCollectionDescriptor(
      generation: UUID(uuidString: generation)!,
      metadataZone: CloudZoneID(name: metadata, ownerName: "owner"),
      payloadZone: CloudZoneID(name: payload, ownerName: "owner")
    )
  }

  func namespace(_ descriptor: CloudCollectionDescriptor) -> CloudSyncNamespace {
    descriptor.namespace(cloudScope: "private", accountLineage: "account-a")
  }

  func binding(_ descriptor: CloudCollectionDescriptor) -> ICloudSyncNamespaceBinding {
    ICloudSyncNamespaceBinding(
      scope: "private",
      accountLineage: "account-a",
      generation: descriptor.generation,
      zones: Set(descriptor.zones.map {
        ICloudSyncZoneBinding(name: $0.name, ownerName: $0.ownerName)
      })
    )
  }
}

private actor PausingLifecycleCallCounter {
  private var count = 0
  private var startWaiters: [CheckedContinuation<Void, Never>] = []
  private var firstRelease: CheckedContinuation<Void, Never>?

  func run() async {
    count += 1
    if count == 1 {
      for waiter in startWaiters { waiter.resume() }
      startWaiters = []
      await withCheckedContinuation { firstRelease = $0 }
    }
  }

  func waitUntilFirstCallStarts() async {
    if count > 0 { return }
    await withCheckedContinuation { startWaiters.append($0) }
  }

  func releaseFirstCall() { firstRelease?.resume() }
  func value() -> Int { count }
}

/// Mirrors the `cloud-collection-state.json` keys that any build wrote. Older builds decode it.
struct CollectionStateFile: Codable {
  struct LegacyReset: Codable {
    let id: UUID
    let priorNamespace: CloudSyncNamespace
    let recoveryStoreID: UUID?
  }

  static let keys: Set<String> = [
    "version", "hasSyncedBefore", "cleanupZones", "deletionState", "encryptedDataReset",
  ]

  let version: Int
  let hasSyncedBefore: Bool
  let cleanupZones: Set<CloudZoneID>
  let deletionState: String?
  let encryptedDataReset: LegacyReset?
}

actor LifecycleCallCounter {
  private var count = 0
  func record() { count += 1 }
  func value() -> Int { count }
}

actor TestCloudCollectionLocalStore: CloudCollectionLocalStore {
  enum Event: Equatable {
    case stagedCleanup(Set<CloudZoneID>)
    case finishedCleanup(Set<CloudZoneID>)
    case purged
    case seededRecovery(CloudSyncNamespace)
  }
  private var active: CloudSyncNamespace?
  private var known: Bool
  private var cleanup: Set<CloudZoneID> = []
  private var keptAfterReset = false
  private var log: [Event] = []

  init(active: CloudSyncNamespace?, hasSyncedBefore: Bool) {
    self.active = active
    known = hasSyncedBefore
  }

  func state() -> CloudCollectionLocalState {
    CloudCollectionLocalState(
      hasSyncedBefore: known,
      activeNamespace: active,
      cleanupZones: cleanup,
      keptAfterReset: keptAfterReset
    )
  }

  func stageCleanup(_ zones: Set<CloudZoneID>) {
    cleanup.formUnion(zones)
    log.append(.stagedCleanup(zones))
  }

  func finishCleanup(_ zones: Set<CloudZoneID>) {
    cleanup.subtract(zones)
    log.append(.finishedCleanup(zones))
  }

  func stopAfterDataReset(in namespace: CloudSyncNamespace) -> Bool {
    guard active == namespace else { return false }
    active = nil
    keptAfterReset = true
    known = true
    log.append(.purged)
    return true
  }


  func activeNamespace() -> CloudSyncNamespace? { active }
  func events() -> [Event] { log }
}

actor TestCloudCollectionSyncDriver: CloudCollectionSyncDriver {
  enum Event: Equatable {
    case scheduled(CloudSyncNamespace)
    case preparedManualRetry(CloudSyncNamespace)
    case fetched(CloudSyncNamespace)
    case sent(CloudSyncNamespace)
  }
  private var values: [Event] = []
  private var nextFetchResult: CloudCollectionFetchResult = .fetched(nil)
  private var nextSendResult: CloudCollectionSendResult = .sent
  private var nextFetchIssue: SyncedContentSyncIssue?
  private var nextSendIssue: SyncedContentSyncIssue?
  private var nextFetchIsolation: ICloudAccountGateError?
  private var shouldPauseNextFetch = false
  private var pausedFetch = false
  private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
  private var fetchRelease: CheckedContinuation<Void, Never>?

  func fetch(_ context: CloudCollectionSyncContext) async throws -> CloudCollectionFetchResult {
    let namespace = context.namespace
    values.append(.fetched(namespace))
    if shouldPauseNextFetch {
      shouldPauseNextFetch = false
      pausedFetch = true
      pauseWaiters.forEach { $0.resume() }
      pauseWaiters = []
      await withCheckedContinuation { fetchRelease = $0 }
    }
    if let nextFetchIssue {
      self.nextFetchIssue = nil
      throw CloudSyncIssueError(nextFetchIssue)
    }
    if let nextFetchIsolation {
      self.nextFetchIsolation = nil
      throw nextFetchIsolation
    }
    defer { nextFetchResult = .fetched(nil) }
    return nextFetchResult
  }
  func prepareAutomaticSync(_ context: CloudCollectionSyncContext) {
    values.append(.scheduled(context.namespace))
  }
  func prepareManualRetry(_ context: CloudCollectionSyncContext) {
    values.append(.preparedManualRetry(context.namespace))
  }
  func send(_ context: CloudCollectionSyncContext) throws -> CloudCollectionSendResult {
    values.append(.sent(context.namespace))
    if let nextSendIssue {
      self.nextSendIssue = nil
      throw CloudSyncIssueError(nextSendIssue)
    }
    defer { nextSendResult = .sent }
    return nextSendResult
  }
  func events() -> [Event] { values }
  func resetNextFetch(_ result: CloudCollectionFetchResult) { nextFetchResult = result }
  func resetNextSend(_ result: CloudCollectionSendResult) { nextSendResult = result }
  func failNextFetch(_ issue: SyncedContentSyncIssue) { nextFetchIssue = issue }
  func failNextSend(_ issue: SyncedContentSyncIssue) { nextSendIssue = issue }
  func isolateNextFetch(_ error: ICloudAccountGateError) { nextFetchIsolation = error }

  func pauseNextFetch() { shouldPauseNextFetch = true }

  func waitUntilFetchPauses() async {
    if pausedFetch { return }
    await withCheckedContinuation { pauseWaiters.append($0) }
  }

  func resumeFetch() {
    fetchRelease?.resume()
    fetchRelease = nil
    pausedFetch = false
  }
}

actor LifecycleAutomaticTransportProbe: CloudRecordTransport,
  CloudAutomaticSyncConfiguring, CloudAutomaticSyncScheduling {
  private let namespace: CloudSyncNamespace?
  private var recorded: [String] = []
  private let mailbox = CloudRecordTransportMailbox()
  private var sendGate: RecordSendGate?
  private var workCompleted: (@Sendable () -> Void)?

  init(namespace: CloudSyncNamespace? = nil) {
    self.namespace = namespace
  }

  func onNextWorkCompletion(_ action: @escaping @Sendable () -> Void) { workCompleted = action }
  func authorizeSend() async throws { try await sendGate?() }
  func hasSendGate() -> Bool { sendGate != nil }
  func reset() { recorded.append("reset"); mailbox.reset() }
  private func didCompleteWork() { workCompleted?(); workCompleted = nil }
  func enqueue(_ batch: CloudSyncBatch) {
    mailbox.append(.batch(CloudPendingBatch(batch: batch, outbound: nil)))
  }
  func enqueueAccountChange(after batch: CloudSyncBatch) {
    enqueue(batch)
    mailbox.append(.accountChange(UUID()))
  }
  func pendingEvent() -> CloudRecordTransportEvent? { mailbox.first }
  func events() -> [String] { recorded }
  func start(state: CloudEngineStateEnvelope?) { recorded.append("started") }
  func configureAutomaticSync(
    workAvailableHandler: @escaping WorkAvailableHandler,
    recordSendGate: @escaping RecordSendGate,
    takeEndedUndoWait: @escaping EndedUndoWait
  ) {
    sendGate = recordSendGate
    mailbox.configure { [weak self] in
      await workAvailableHandler()
      await self?.didCompleteWork()
    }
  }
  func scheduleAutomaticSync(_ batch: CloudOutboundBatch) { recorded.append("scheduled") }
  func requestFetch() { recorded.append("requested") }
  func fetch(scope: CloudFetchScope) throws -> CloudFetchedBatch {
    recorded.append("fetched")
    guard let namespace else { throw CloudTransportError.syncAlreadyRunning }
    return CloudFetchedBatch(
      id: UUID(),
      items: [],
      zoneEvents: namespace.zones.map(CloudZoneEvent.fetched),
      engineState: CloudEngineStateEnvelope(
        namespace: namespace,
        serialization: Data("completed-fetch".utf8),
        requiresInitialFetch: false
      )
    )
  }
  func send(_ batch: CloudOutboundBatch) throws -> CloudSentBatch {
    recorded.append("sent")
    throw CloudTransportError.syncAlreadyRunning
  }
  func confirmApplied(_ batchID: UUID) throws { _ = try mailbox.confirm(batchID) }
  func fetchRecord(_ id: CloudRecordID, fields: Set<String>) -> CloudRecordSnapshot? { nil }
  func fetchAsset(
    _ id: CloudRecordID, field: String, destination: CloudAssetDestination
  ) -> CloudAssetReceipt? { nil }
}
