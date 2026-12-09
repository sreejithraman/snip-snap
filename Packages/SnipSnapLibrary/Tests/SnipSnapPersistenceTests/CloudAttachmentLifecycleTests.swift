import CryptoKit
import Foundation
import SnipSnapCore
import XCTest

@testable import SnipSnapPersistence

final class CloudAttachmentLifecycleTests: XCTestCase {
  // MARK: Publication lifecycle

  func testReplayedPayloadAndMetadataAcceptanceChangesNothing() async throws {
    let fixture = try await makeLocalAttachmentFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pending = fixture.publication
    let queuedUpload = try XCTUnwrap(pending.sourceURL)
    let acceptPayload = CloudAttachmentTransition.payloadAccepted(
      attachmentID: pending.metadata.attachmentID,
      expectedRevision: pending.revision,
      shadowData: Data("payload-shadow".utf8),
      systemFields: Data("payload-fields".utf8)
    )

    try await commit(fixture.library, [acceptPayload])
    let payloadStorage = try await attachmentStorage(fixture.library)
    let payloadPublication = try XCTUnwrap(payloadStorage.publications.first)
    XCTAssertTrue(payloadPublication.payloadAccepted)
    XCTAssertFalse(payloadPublication.metadataAccepted)
    XCTAssertEqual(payloadPublication.revision, pending.revision + 1)
    XCTAssertNil(payloadPublication.sourceURL)
    XCTAssertFalse(FileManager.default.fileExists(atPath: queuedUpload.path))

    try await commit(fixture.library, [acceptPayload])
    let payloadReplay = try await attachmentStorage(fixture.library)
    XCTAssertEqual(payloadReplay, payloadStorage)

    let acceptMetadata = CloudAttachmentTransition.metadataAccepted(
      attachmentID: pending.metadata.attachmentID,
      expectedRevision: payloadPublication.revision,
      shadowData: Data("metadata-shadow".utf8),
      systemFields: Data("metadata-fields".utf8)
    )
    try await commit(fixture.library, [acceptMetadata])
    let publishedStorage = try await attachmentStorage(fixture.library)
    let published = try XCTUnwrap(publishedStorage.publications.first)
    XCTAssertTrue(published.metadataAccepted)
    XCTAssertEqual(published.revision, payloadPublication.revision + 1)

    try await commit(fixture.library, [acceptMetadata, acceptPayload])
    let publishedReplay = try await attachmentStorage(fixture.library)
    XCTAssertEqual(publishedReplay, publishedStorage)
  }

  func testStaleAttachmentTransitionsThrowAndLeaveStorageUnchanged() async throws {
    let fixture = try await makeLocalAttachmentFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pending = fixture.publication
    let attachmentID = pending.metadata.attachmentID
    let queuedUpload = try XCTUnwrap(pending.sourceURL)

    try await assertStaleTransition(
      fixture.library,
      .payloadAccepted(
        attachmentID: attachmentID,
        expectedRevision: pending.revision + 1,
        shadowData: Data("payload-shadow".utf8),
        systemFields: Data()
      )
    )
    XCTAssertTrue(FileManager.default.fileExists(atPath: queuedUpload.path))
    try await assertStaleTransition(
      fixture.library,
      .metadataAccepted(
        attachmentID: attachmentID,
        expectedRevision: pending.revision,
        shadowData: Data("metadata-shadow".utf8),
        systemFields: Data()
      )
    )
    try await assertStaleTransition(
      fixture.library,
      .metadataDeleteAccepted(attachmentID: attachmentID, expectedRevision: pending.revision)
    )

    try await commit(fixture.library, [.payloadAccepted(
      attachmentID: attachmentID,
      expectedRevision: pending.revision,
      shadowData: Data("payload-shadow".utf8),
      systemFields: Data()
    )])
    try await assertStaleTransition(
      fixture.library,
      .payloadCollision(
        attachmentID: attachmentID,
        expectedRevision: pending.revision + 1,
        replacementIdentity: CloudTextStorageIdentity(
          zoneName: "payload",
          ownerName: "owner",
          recordName: UUID().uuidString.lowercased()
        )
      )
    )
  }

  func testRemovingAnAttachmentWithAPendingPayloadDropsItsPublicationAndOwesItsUploadACleanup() async throws {
    let fixture = try await makeLocalAttachmentFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let queuedUpload = try XCTUnwrap(fixture.publication.sourceURL, "The pending payload must have an upload copy.")
    _ = try await fixture.library.perform(.delete(ids: [fixture.snipID]), sortedBy: .manual)

    try await reconcile(fixture.library)

    let removed = try await attachmentStorage(fixture.library)
    XCTAssertTrue(removed.publications.isEmpty, "Never-published metadata needs no retained publication.")
    XCTAssertEqual(removed.cleanups.count, 1, "The upload may be in flight, so it must be owed a cleanup.")
    let cleanup = try XCTUnwrap(removed.cleanups.first, "The abandoned upload must have a cleanup.")
    XCTAssertEqual(cleanup.identity, fixture.publication.metadata.payloadIdentity, "The cleanup must name the abandoned payload.")
    XCTAssertNil(cleanup.shadowData, "CloudKit has not accepted a payload shadow yet.")
    XCTAssertNil(cleanup.blockedByAttachmentID, "No metadata ever named this payload.")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: queuedUpload.deletingLastPathComponent().path),
      "The abandoned upload copy must be removed after saving."
    )
    XCTAssertEqual(uploadDirectoryNames(root: fixture.root), [], "No upload directory may outlive the removal.")
  }

  func testRemovingAnAttachmentWithAnAcceptedPayloadCleansItUpAfterItsMetadataDelete() async throws {
    let fixture = try await makeLocalAttachmentFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pending = fixture.publication
    let queuedUpload = try XCTUnwrap(pending.sourceURL, "The pending payload must have an upload copy.")
    let payloadShadow = Data("payload-shadow".utf8)
    try await commit(fixture.library, [.payloadAccepted(
      attachmentID: pending.metadata.attachmentID,
      expectedRevision: pending.revision,
      shadowData: payloadShadow,
      systemFields: Data("payload-fields".utf8)
    )])
    _ = try await fixture.library.perform(.delete(ids: [fixture.snipID]), sortedBy: .manual)

    try await reconcile(fixture.library)

    let removed = try await attachmentStorage(fixture.library)
    let publication = try XCTUnwrap(removed.publications.first, "A metadata save may be in flight, so the publication must stay.")
    XCTAssertFalse(publication.isLocallyPresent, "The retained publication must record its removal.")
    XCTAssertTrue(removed.cleanups.isEmpty, "The payload must wait until its metadata is gone.")
    try await commit(fixture.library, [.metadataDeleteAccepted(
      attachmentID: publication.metadata.attachmentID,
      expectedRevision: publication.revision
    )])
    let deleted = try await attachmentStorage(fixture.library)
    XCTAssertTrue(deleted.publications.isEmpty, "An accepted metadata delete must retire the publication.")
    XCTAssertEqual(deleted.cleanups.count, 1, "An accepted metadata delete must owe one payload cleanup.")
    let cleanup = try XCTUnwrap(deleted.cleanups.first, "The accepted payload must have a cleanup.")
    XCTAssertEqual(cleanup.identity, pending.metadata.payloadIdentity, "The cleanup must name the accepted payload.")
    XCTAssertEqual(cleanup.shadowData, payloadShadow, "The cleanup must retain the accepted payload shadow.")
    XCTAssertNil(cleanup.blockedByAttachmentID, "There is no replacement at this location.")
    XCTAssertNil(cleanup.lastFailure, "The new cleanup must have no failure.")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: queuedUpload.deletingLastPathComponent().path),
      "Accepting the payload must release its upload copy."
    )
    XCTAssertEqual(uploadDirectoryNames(root: fixture.root), [], "No upload directory may remain.")
  }

  func testRemovingAnAttachmentAfterItsFileWasReplacedKeepsItUntilItsMetadataDeleteIsAccepted() async throws {
    let fixture = try await makeLocalAttachmentFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let published = try await publishLocalAttachment(fixture)
    try await replaceFixtureFile(fixture)
    let replacedStorage = try await attachmentStorage(fixture.library)
    let replaced = try XCTUnwrap(replacedStorage.publications.first, "The replacement must keep the publication.")
    let upload = try XCTUnwrap(replaced.sourceURL, "The replacement payload must have an upload copy.")
    _ = try await fixture.library.perform(.delete(ids: [fixture.snipID]), sortedBy: .manual)

    try await reconcile(fixture.library)

    let removed = try await attachmentStorage(fixture.library)
    let publication = try XCTUnwrap(removed.publications.first, "Published metadata must be deleted before retiring the publication.")
    XCTAssertFalse(publication.isLocallyPresent, "The kept publication must record its removal.")
    XCTAssertEqual(publication.priorPayloadIdentity, published.metadata.payloadIdentity, "The published payload must remain owed after the replacement is removed.")
    XCTAssertEqual(removed.cleanups.count, 1, "Only the abandoned replacement upload may be owed now.")
    XCTAssertEqual(removed.cleanups.first?.identity, replaced.metadata.payloadIdentity, "The immediate cleanup must name the replacement upload.")
    XCTAssertNil(removed.cleanups.first?.shadowData, "The abandoned upload has no accepted shadow.")
    XCTAssertFalse(FileManager.default.fileExists(atPath: upload.deletingLastPathComponent().path), "The abandoned upload copy must be removed.")
    let reopened = try SwiftDataSnipLibrary(storeURL: fixture.storeURL)
    let reopenedStorage = try await attachmentStorage(reopened)
    XCTAssertEqual(reopenedStorage, removed, "Removal must preserve both payload obligations across a reopen.")
    try await commit(reopened, [.metadataDeleteAccepted(
      attachmentID: publication.metadata.attachmentID,
      expectedRevision: publication.revision
    )])
    let deleted = try await attachmentStorage(reopened)
    XCTAssertTrue(deleted.publications.isEmpty, "The accepted metadata delete must retire the publication.")
    XCTAssertEqual(Set(deleted.cleanups.map(\.identity)), Set([published.metadata.payloadIdentity, replaced.metadata.payloadIdentity]), "Both payloads must be owed cleanup after the metadata is gone.")
    XCTAssertEqual(deleted.cleanups.first(where: { $0.identity == published.metadata.payloadIdentity })?.shadowData, published.payloadShadowData, "The published payload's cleanup must keep its shadow.")
  }

  func testFetchingMetadataDeletionAfterAReplacementWasRemovedOwesBothPayloadsCleanup() async throws {
    let fixture = try await makeLocalAttachmentFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let published = try await publishLocalAttachment(fixture)
    try await replaceFixtureFile(fixture)
    let replacedStorage = try await attachmentStorage(fixture.library)
    let replaced = try XCTUnwrap(replacedStorage.publications.first, "The replacement must keep the publication.")
    XCTAssertFalse(replaced.payloadAccepted, "The replacement payload must still be pending.")
    XCTAssertEqual(replaced.priorPayloadIdentity, published.metadata.payloadIdentity, "The row must retain the published payload.")
    _ = try await fixture.library.perform(.delete(ids: [fixture.snipID]), sortedBy: .manual)
    try await reconcile(fixture.library)

    try await commit(fixture.library, [.remoteMetadataDeleted(
      metadataIdentity: published.metadataIdentity
    )])

    let deleted = try await attachmentStorage(fixture.library)
    XCTAssertTrue(deleted.publications.isEmpty, "The fetched metadata delete must retire the publication.")
    XCTAssertEqual(deleted.cleanups.count, 2, "Each payload must have exactly one cleanup.")
    XCTAssertEqual(Set(deleted.cleanups.map(\.identity)), Set([published.metadata.payloadIdentity, replaced.metadata.payloadIdentity]), "Both payloads must be owed cleanup after the fetched metadata delete.")
    XCTAssertEqual(deleted.cleanups.first(where: { $0.identity == published.metadata.payloadIdentity })?.shadowData, published.payloadShadowData, "The published payload's cleanup must keep its accepted shadow.")
  }

  func testRemovalSaveFailureKeepsThePublicationAndQueuedUploadAfterReopen() async throws {
    let fixture = try await makeLocalAttachmentFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let upload = try XCTUnwrap(fixture.publication.sourceURL, "The pending payload must have an upload copy.")
    _ = try await fixture.library.perform(.delete(ids: [fixture.snipID]), sortedBy: .manual)
    let before = try await attachmentStorage(fixture.library)
    let failing = try failingLibrary(storeURL: fixture.storeURL)

    do {
      try await reconcile(failing)
      XCTFail("The injected save failure must abort the removal.")
    } catch is InjectedSaveFailure {}

    let reopened = try SwiftDataSnipLibrary(storeURL: fixture.storeURL)
    let after = try await attachmentStorage(reopened)
    XCTAssertEqual(after, before, "A failed removal must persist neither lifecycle changes nor cleanups.")
    XCTAssertTrue(FileManager.default.fileExists(atPath: upload.path), "A failed removal must retain the queued upload copy.")
  }

  func testTransitionSaveFailureLeavesPublicationsCleanupsAndQueuedUploadUnchanged() async throws {
    let fixture = try await makeLocalAttachmentFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pending = fixture.publication
    let queuedUpload = try XCTUnwrap(pending.sourceURL)
    let removedRemotely = try await acceptRemoteAttachment(
      fixture.library,
      snipID: UUID(),
      position: 0,
      fileName: "removed.txt",
      bytes: Data("removed on another device".utf8)
    )
    try await commit(fixture.library, [.remoteMetadataDeleted(
      metadataIdentity: remoteMetadataIdentity(for: removedRemotely.attachmentID)
    )])
    let before = try await attachmentStorage(fixture.library)
    let cleanup = try XCTUnwrap(before.cleanups.first)
    XCTAssertEqual(cleanup.identity, removedRemotely.payloadIdentity)
    let transitions: [CloudAttachmentTransition] = [
      .payloadAccepted(
        attachmentID: pending.metadata.attachmentID,
        expectedRevision: pending.revision,
        shadowData: Data("payload-shadow".utf8),
        systemFields: Data()
      ),
      .cleanupAccepted(identity: cleanup.identity, expectedRevision: cleanup.revision),
    ]
    let failing = try failingLibrary(storeURL: fixture.storeURL)

    do {
      try await commit(failing, transitions)
      XCTFail("The injected save failure must abort the transition commit.")
    } catch is InjectedSaveFailure {}

    let afterFailure = try await attachmentStorage(fixture.library)
    XCTAssertEqual(afterFailure, before)
    XCTAssertTrue(FileManager.default.fileExists(atPath: queuedUpload.path))

    try await commit(fixture.library, transitions)

    let afterRetry = try await attachmentStorage(fixture.library)
    let accepted = try XCTUnwrap(afterRetry.publications.first)
    XCTAssertTrue(accepted.payloadAccepted)
    XCTAssertEqual(accepted.revision, pending.revision + 1)
    XCTAssertTrue(afterRetry.cleanups.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: queuedUpload.path))
  }

  func testReconcileSaveFailureCreatesNoPublicationOrQueuedUpload() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let bytes = Data("queued only after a saved reconcile".utf8)
    let source = root.appendingPathComponent("local.txt")
    try bytes.write(to: source)
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    try await addSnip(to: library, attaching: [source])
    let failing = try failingLibrary(storeURL: storeURL)

    do {
      try await reconcile(failing)
      XCTFail("The injected save failure must abort the reconcile.")
    } catch is InjectedSaveFailure {}

    let afterFailure = try await attachmentStorage(library)
    XCTAssertTrue(afterFailure.publications.isEmpty)
    XCTAssertTrue(afterFailure.cleanups.isEmpty)
    XCTAssertEqual(uploadDirectoryNames(root: root), [])

    try await reconcile(library)

    let afterRetry = try await attachmentStorage(library)
    XCTAssertEqual(afterRetry.publications.count, 1)
    let publication = try XCTUnwrap(afterRetry.publications.first)
    XCTAssertFalse(publication.payloadAccepted)
    let queuedUpload = try XCTUnwrap(publication.sourceURL)
    XCTAssertEqual(try Data(contentsOf: queuedUpload), bytes)
    XCTAssertEqual(
      uploadDirectoryNames(root: root),
      [queuedUpload.deletingLastPathComponent().lastPathComponent]
    )
  }

  func testClearingManuallyRetryableFailuresKeepsAutomaticAndBlockedFailures() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let failures: [CloudAttachmentFailure] = [
      .retryable, .quotaExceeded, .updateRequired, .accessDenied, .rejected,
      .attachmentMissing, .invalidRecord, .zoneMissing, .localStorage,
    ]
    let clearedFailures: Set<CloudAttachmentFailure> = [
      .quotaExceeded, .rejected, .attachmentMissing, .invalidRecord, .zoneMissing, .localStorage,
    ]
    var publicationFailures: [UUID: CloudAttachmentFailure] = [:]
    var cleanupFailures: [CloudTextStorageIdentity: CloudAttachmentFailure] = [:]
    var deletedRemotely: [CloudAttachmentTransition] = []
    for failure in failures {
      let published = try await acceptRemoteAttachment(
        library,
        snipID: UUID(),
        position: 0,
        fileName: "\(failure.rawValue).txt",
        bytes: Data(failure.rawValue.utf8)
      )
      publicationFailures[published.attachmentID] = failure
      let removed = try await acceptRemoteAttachment(
        library,
        snipID: UUID(),
        position: 0,
        fileName: "removed-\(failure.rawValue).txt",
        bytes: Data("removed \(failure.rawValue)".utf8)
      )
      cleanupFailures[removed.payloadIdentity] = failure
      deletedRemotely.append(.remoteMetadataDeleted(
        metadataIdentity: remoteMetadataIdentity(for: removed.attachmentID)
      ))
    }
    try await commit(library, deletedRemotely)
    let queued = try await attachmentStorage(library)
    XCTAssertEqual(queued.publications.count, failures.count)
    XCTAssertEqual(queued.cleanups.count, failures.count)
    var failedTransitions: [CloudAttachmentTransition] = []
    for publication in queued.publications {
      let failure = try XCTUnwrap(publicationFailures[publication.metadata.attachmentID])
      failedTransitions.append(.operationFailed(
        attachmentID: publication.metadata.attachmentID,
        expectedRevision: publication.revision,
        failure: failure
      ))
    }
    for cleanup in queued.cleanups {
      let failure = try XCTUnwrap(cleanupFailures[cleanup.identity])
      failedTransitions.append(.cleanupFailed(
        identity: cleanup.identity,
        expectedRevision: cleanup.revision,
        failure: failure
      ))
    }
    try await commit(library, failedTransitions)
    let failed = try await attachmentStorage(library)

    try await library.clearManuallyRetryableCloudAttachmentFailures(namespaceKey: namespace)

    let cleared = try await attachmentStorage(library)
    XCTAssertEqual(cleared.publications.count, failures.count)
    XCTAssertEqual(cleared.cleanups.count, failures.count)
    for publication in cleared.publications {
      let attachmentID = publication.metadata.attachmentID
      let failure = try XCTUnwrap(publicationFailures[attachmentID])
      let before = try XCTUnwrap(failed.publications.first(where: {
        $0.metadata.attachmentID == attachmentID
      }))
      XCTAssertEqual(before.lastFailure, failure)
      if clearedFailures.contains(failure) {
        XCTAssertNil(publication.lastFailure, "\(failure)")
        XCTAssertEqual(publication.revision, before.revision + 1, "\(failure)")
      } else {
        XCTAssertEqual(publication.lastFailure, failure)
        XCTAssertEqual(publication.revision, before.revision, "\(failure)")
      }
    }
    for cleanup in cleared.cleanups {
      let failure = try XCTUnwrap(cleanupFailures[cleanup.identity])
      let before = try XCTUnwrap(failed.cleanups.first(where: { $0.identity == cleanup.identity }))
      XCTAssertEqual(before.lastFailure, failure)
      if clearedFailures.contains(failure) {
        XCTAssertNil(cleanup.lastFailure, "\(failure)")
        XCTAssertEqual(cleanup.revision, before.revision + 1, "\(failure)")
      } else {
        XCTAssertEqual(cleanup.lastFailure, failure)
        XCTAssertEqual(cleanup.revision, before.revision, "\(failure)")
      }
    }

    try await library.clearManuallyRetryableCloudAttachmentFailures(namespaceKey: namespace)

    let clearedAgain = try await attachmentStorage(library)
    XCTAssertEqual(clearedAgain, cleared)
  }

  func testChangedBytesOfAPublishedAttachmentQueueOneCleanupForTheOldPayloadAfterReopen() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("local.txt")
    try Data("published bytes".utf8).write(to: source)
    let storeURL = root.appendingPathComponent("store")
    let attachmentID: UUID
    let oldPayload: CloudTextStorageIdentity
    do {
      let library = try SwiftDataSnipLibrary(storeURL: storeURL)
      try await addSnip(to: library, attaching: [source])
      try await reconcile(library)
      let pendingStorage = try await attachmentStorage(library)
      let pending = try XCTUnwrap(pendingStorage.publications.first)
      attachmentID = pending.metadata.attachmentID
      oldPayload = pending.metadata.payloadIdentity
      try await commit(library, [.payloadAccepted(
        attachmentID: attachmentID,
        expectedRevision: pending.revision,
        shadowData: Data("old-payload-shadow".utf8),
        systemFields: Data("old-payload-fields".utf8)
      )])
      try await commit(library, [.metadataAccepted(
        attachmentID: attachmentID,
        expectedRevision: pending.revision + 1,
        shadowData: Data("old-metadata-shadow".utf8),
        systemFields: Data("old-metadata-fields".utf8)
      )])
      let publishedStorage = try await attachmentStorage(library)
      let published = try XCTUnwrap(publishedStorage.publications.first)
      XCTAssertTrue(published.metadataAccepted)
      let durableFile = try XCTUnwrap(published.localSourceURL)
      try Data("bytes changed in place after publishing".utf8).write(to: durableFile)

      try await reconcile(library)

      let changedStorage = try await attachmentStorage(library)
      let changed = try XCTUnwrap(changedStorage.publications.first)
      XCTAssertEqual(changed.priorPayloadIdentity, oldPayload)
      XCTAssertEqual(changed.priorPayloadShadowData, Data("old-payload-shadow".utf8))
      XCTAssertNotEqual(changed.metadata.payloadIdentity, oldPayload)
      XCTAssertFalse(changed.payloadAccepted)
      XCTAssertFalse(changed.metadataAccepted)
      XCTAssertNotNil(changed.sourceURL)
      XCTAssertTrue(changedStorage.cleanups.isEmpty)
    }

    let reopened = try SwiftDataSnipLibrary(storeURL: storeURL)
    let reopenedStorage = try await attachmentStorage(reopened)
    let replacement = try XCTUnwrap(reopenedStorage.publications.first)
    XCTAssertEqual(replacement.priorPayloadIdentity, oldPayload)
    try await commit(reopened, [.payloadAccepted(
      attachmentID: attachmentID,
      expectedRevision: replacement.revision,
      shadowData: Data("new-payload-shadow".utf8),
      systemFields: Data("new-payload-fields".utf8)
    )])
    let payloadStorage = try await attachmentStorage(reopened)
    XCTAssertTrue(payloadStorage.cleanups.isEmpty)
    XCTAssertEqual(payloadStorage.publications.first?.priorPayloadIdentity, oldPayload)

    try await commit(reopened, [.metadataAccepted(
      attachmentID: attachmentID,
      expectedRevision: replacement.revision + 1,
      shadowData: Data("new-metadata-shadow".utf8),
      systemFields: Data("new-metadata-fields".utf8)
    )])

    let republishedStorage = try await attachmentStorage(reopened)
    XCTAssertEqual(republishedStorage.cleanups.map(\.identity), [oldPayload])
    XCTAssertEqual(
      republishedStorage.cleanups.first?.shadowData,
      Data("old-payload-shadow".utf8)
    )
    let republished = try XCTUnwrap(republishedStorage.publications.first)
    XCTAssertTrue(republished.metadataAccepted)
    XCTAssertNil(republished.priorPayloadIdentity)
    XCTAssertNil(republished.priorPayloadShadowData)
  }

  func testChangedBytesBeforeFirstMetadataPublishesDeferAcceptedPayloadCleanups() async throws {
    let fixture = try await makeLocalAttachmentFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pending = fixture.publication
    let attachmentID = pending.metadata.attachmentID
    let oldPayload = pending.metadata.payloadIdentity
    let oldShadow = Data("old-payload-shadow".utf8)
    try await commit(fixture.library, [.payloadAccepted(
      attachmentID: attachmentID,
      expectedRevision: pending.revision,
      shadowData: oldShadow,
      systemFields: Data("old-payload-fields".utf8)
    )])
    let acceptedStorage = try await attachmentStorage(fixture.library)
    let accepted = try XCTUnwrap(acceptedStorage.publications.first)
    XCTAssertTrue(accepted.payloadAccepted)
    XCTAssertFalse(accepted.metadataAccepted)
    let durableFile = try XCTUnwrap(accepted.localSourceURL)
    try Data("bytes changed before the metadata published".utf8).write(to: durableFile)

    try await reconcile(fixture.library)

    let changedStorage = try await attachmentStorage(fixture.library)
    let changed = try XCTUnwrap(changedStorage.publications.first)
    let replacementPayload = changed.metadata.payloadIdentity
    XCTAssertNotEqual(replacementPayload, oldPayload)
    XCTAssertFalse(changed.payloadAccepted)
    XCTAssertNotNil(changed.sourceURL, "The new bytes must queue an upload.")
    XCTAssertEqual(changed.priorPayloadIdentity, oldPayload)
    XCTAssertEqual(changed.priorPayloadShadowData, oldShadow)
    XCTAssertTrue(changedStorage.cleanups.isEmpty, "A first metadata save may already name the old payload.")

    let replacementShadow = Data("replacement-payload-shadow".utf8)
    try await commit(fixture.library, [.payloadAccepted(
      attachmentID: attachmentID,
      expectedRevision: changed.revision,
      shadowData: replacementShadow,
      systemFields: Data()
    )])
    let latestBytes = Data("bytes from a second edit".utf8)
    try latestBytes.write(to: durableFile)
    try await reconcile(fixture.library)

    let latestStorage = try await attachmentStorage(fixture.library)
    let latest = try XCTUnwrap(latestStorage.publications.first)
    XCTAssertNotEqual(latest.metadata.payloadIdentity, replacementPayload)
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(latest.sourceURL)), latestBytes)
    XCTAssertEqual(latest.priorPayloadIdentity, oldPayload)
    XCTAssertEqual(latest.priorPayloadShadowData, oldShadow)
    XCTAssertEqual(latestStorage.cleanups.map(\.identity), [replacementPayload])
    let blockedCleanup = try XCTUnwrap(latestStorage.cleanups.first)
    XCTAssertEqual(blockedCleanup.shadowData, replacementShadow)
    XCTAssertEqual(blockedCleanup.blockedByAttachmentID, attachmentID)

    try await commit(fixture.library, [.payloadAccepted(
      attachmentID: attachmentID,
      expectedRevision: latest.revision,
      shadowData: Data("latest-payload-shadow".utf8),
      systemFields: Data()
    )])
    let beforePublish = try await attachmentStorage(fixture.library)
    let uploaded = try XCTUnwrap(beforePublish.publications.first)
    XCTAssertEqual(beforePublish.cleanups, [blockedCleanup])
    XCTAssertEqual(uploaded.priorPayloadIdentity, oldPayload)
    try await commit(fixture.library, [.metadataAccepted(
      attachmentID: attachmentID,
      expectedRevision: uploaded.revision,
      shadowData: Data("latest-metadata-shadow".utf8),
      systemFields: Data()
    )])

    let published = try await attachmentStorage(fixture.library)
    XCTAssertTrue(published.publications.first?.metadataAccepted == true)
    XCTAssertNil(published.publications.first?.priorPayloadIdentity)
    XCTAssertEqual(Set(published.cleanups.map(\.identity)), Set([oldPayload, replacementPayload]))
    let oldCleanup = try XCTUnwrap(published.cleanups.first { $0.identity == oldPayload })
    XCTAssertEqual(oldCleanup.shadowData, oldShadow)
    XCTAssertNil(oldCleanup.blockedByAttachmentID)
  }

  // MARK: Helpers

  var namespace: CloudSyncNamespaceKey {
    CloudSyncNamespaceKey(rawValue: "attachment-lifecycle")
  }

  private func publishLocalAttachment(_ fixture: LocalAttachmentFixture) async throws -> CloudAttachmentPublication {
    let pending = fixture.publication
    try await commit(fixture.library, [.payloadAccepted(
      attachmentID: pending.metadata.attachmentID,
      expectedRevision: pending.revision,
      shadowData: Data("published-payload-shadow".utf8),
      systemFields: Data()
    )])
    let payloadStorage = try await attachmentStorage(fixture.library)
    let payload = try XCTUnwrap(payloadStorage.publications.first, "Accepting the payload must keep its publication.")
    try await commit(fixture.library, [.metadataAccepted(
      attachmentID: payload.metadata.attachmentID,
      expectedRevision: payload.revision,
      shadowData: Data("published-metadata-shadow".utf8),
      systemFields: Data()
    )])
    let publishedStorage = try await attachmentStorage(fixture.library)
    return try XCTUnwrap(publishedStorage.publications.first, "Accepting metadata must keep its publication.")
  }

  private func replaceFixtureFile(_ fixture: LocalAttachmentFixture) async throws {
    let storage = try await attachmentStorage(fixture.library)
    let publication = try XCTUnwrap(storage.publications.first, "The fixture must keep its publication.")
    let source = try XCTUnwrap(publication.localSourceURL, "The fixture must retain its durable file.")
    try Data("replacement file bytes".utf8).write(to: source)
    try await reconcile(fixture.library)
  }

  func makeLocalAttachmentFixture() async throws -> LocalAttachmentFixture {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appendingPathComponent("local.txt")
    try Data("local attachment bytes".utf8).write(to: source)
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let snipID = try await addSnip(to: library, attaching: [source])
    try await reconcile(library)
    let pendingStorage = try await attachmentStorage(library)
    let publication = try XCTUnwrap(pendingStorage.publications.first)
    return LocalAttachmentFixture(
      root: root,
      storeURL: storeURL,
      library: library,
      snipID: snipID,
      publication: publication
    )
  }

  @discardableResult
  func addSnip(
    to library: SwiftDataSnipLibrary,
    attaching sources: [URL] = []
  ) async throws -> UUID {
    let update = try await library.perform(
      .add(
        content: "attachment lifecycle",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: sources,
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = update.outcome else {
      throw LifecycleFixtureError.missingSnip
    }
    return snipID
  }

  func failingLibrary(storeURL: URL) throws -> SwiftDataSnipLibrary {
    try SwiftDataSnipLibrary(
      storeURL: storeURL,
      afterMutationBeforeSave: { throw InjectedSaveFailure.beforeSave }
    )
  }

  func reconcile(_ library: SwiftDataSnipLibrary) async throws {
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace,
      metadataZoneName: "data",
      metadataOwnerName: "owner",
      payloadZoneName: "payload",
      payloadOwnerName: "owner"
    )
  }

  func commit(
    _ library: SwiftDataSnipLibrary,
    _ transitions: [CloudAttachmentTransition]
  ) async throws {
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace,
      transitions: transitions
    )
  }

  func attachmentStorage(
    _ library: SwiftDataSnipLibrary
  ) async throws -> CloudAttachmentStorageSnapshot {
    try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespace)
  }

  private func assertStaleTransition(
    _ library: SwiftDataSnipLibrary,
    _ transition: CloudAttachmentTransition,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    let before = try await attachmentStorage(library)
    do {
      try await commit(library, [transition])
      XCTFail("Expected a stale transition: \(transition)", file: file, line: line)
    } catch {
      XCTAssertEqual(
        error as? CloudAttachmentStorageError,
        .staleTransition,
        file: file,
        line: line
      )
    }
    let after = try await attachmentStorage(library)
    XCTAssertEqual(after, before, file: file, line: line)
  }

  func remoteMetadataIdentity(for attachmentID: UUID) -> CloudTextStorageIdentity {
    CloudTextStorageIdentity(
      zoneName: "data",
      ownerName: "owner",
      recordName: "a-\(attachmentID.uuidString.lowercased())"
    )
  }

  /// Commits remote metadata the way a fetch does, so the attachment appears on its snip
  /// with a `CloudDownloads` path and no local bytes.
  func acceptRemoteAttachment(
    _ library: SwiftDataSnipLibrary,
    snipID: UUID,
    position: Int,
    fileName: String,
    bytes: Data
  ) async throws -> CloudAttachmentMetadataValue {
    let attachmentID = UUID()
    let metadata = CloudAttachmentMetadataValue(
      attachmentID: attachmentID,
      snipID: snipID,
      position: position,
      fileName: fileName,
      contentType: "text/plain",
      byteCount: Int64(bytes.count),
      sha256: Data(SHA256.hash(data: bytes)),
      payloadIdentity: CloudTextStorageIdentity(
        zoneName: "payload",
        ownerName: "owner",
        recordName: UUID().uuidString.lowercased()
      )
    )
    try await commit(library, [.remoteMetadataAccepted(
      metadata: metadata,
      metadataIdentity: remoteMetadataIdentity(for: attachmentID),
      shadowData: Data("metadata-shadow".utf8),
      systemFields: Data("metadata-fields".utf8)
    )])
    return metadata
  }

  private func uploadDirectoryNames(root: URL) -> [String] {
    let uploadRoot = root
      .appendingPathComponent("CloudAttachmentUploads", isDirectory: true)
      .appendingPathComponent(
        CloudAttachmentCacheFiles.namespaceDigest(namespace.rawValue),
        isDirectory: true
      )
    return ((try? FileManager.default.contentsOfDirectory(atPath: uploadRoot.path)) ?? []).sorted()
  }

  func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudAttachmentLifecycleTests-\(UUID().uuidString)", isDirectory: true)
  }
}

enum InjectedSaveFailure: Error {
  case beforeSave
}

private enum LifecycleFixtureError: Error {
  case missingSnip
}

struct LocalAttachmentFixture {
  let root: URL
  let storeURL: URL
  let library: SwiftDataSnipLibrary
  let snipID: UUID
  let publication: CloudAttachmentPublication
}
