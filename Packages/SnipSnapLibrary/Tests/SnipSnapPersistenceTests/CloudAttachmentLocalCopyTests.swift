import CryptoKit
import Foundation
import SnipSnapCore
import XCTest

@testable import SnipSnapPersistence

extension CloudAttachmentLifecycleTests {
  // MARK: Cache install

  func testCacheInstallSaveFailureDiscardsTheStagedFileAndLeavesNoCacheEntry() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let snipID = try await addSnip(to: library)
    let bytes = Data("downloaded once the save works".utf8)
    let metadata = try await acceptRemoteAttachment(
      library,
      snipID: snipID,
      position: 0,
      fileName: "download.txt",
      bytes: bytes
    )
    let filesDirectory = try await cacheFilesDirectory(library, attachmentID: metadata.attachmentID)
    let failing = try failingLibrary(storeURL: storeURL)
    let staged = try await stageDownload(bytes, in: failing)

    do {
      _ = try await installDownload(metadata, bytes: bytes, staged: staged, in: failing)
      XCTFail("The injected save failure must abort the cache install.")
    } catch is InjectedSaveFailure {}

    XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    XCTAssertEqual(regularFileNames(under: filesDirectory), [])
    let afterFailure = try await attachmentStorage(library)
    XCTAssertTrue(afterFailure.cacheEntries.isEmpty)
    let unavailable = try await storedAttachment(library, metadata.attachmentID)
    XCTAssertNil(unavailable.url)

    let retryStaged = try await stageDownload(bytes, in: library)
    let installed = try await installDownload(
      metadata,
      bytes: bytes,
      staged: retryStaged,
      in: library
    )

    XCTAssertEqual(try Data(contentsOf: installed), bytes)
    XCTAssertFalse(FileManager.default.fileExists(atPath: retryStaged.path))
    XCTAssertEqual(regularFileNames(under: filesDirectory), [installed.lastPathComponent])
    let afterRetry = try await attachmentStorage(library)
    XCTAssertEqual(afterRetry.cacheEntries.map(\.attachmentID), [metadata.attachmentID])
    let available = try await storedAttachment(library, metadata.attachmentID)
    XCTAssertEqual(available.url?.path, installed.path)
  }

  func testCacheInstallKeepsOnlyTheNewestDownloadAndEvictsOlderEntries() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let snipID = try await addSnip(to: library)
    let olderBytes = Data("older and larger cached attachment".utf8)
    let newerBytes = Data("newer attachment".utf8)
    XCTAssertGreaterThan(olderBytes.count, newerBytes.count)
    let older = try await acceptRemoteAttachment(
      library,
      snipID: snipID,
      position: 0,
      fileName: "older.txt",
      bytes: olderBytes
    )
    let newer = try await acceptRemoteAttachment(
      library,
      snipID: snipID,
      position: 1,
      fileName: "newer.txt",
      bytes: newerBytes
    )
    let olderFiles = try await cacheFilesDirectory(library, attachmentID: older.attachmentID)
    let firstStaged = try await stageDownload(olderBytes, in: library)
    let firstDownload = try await installDownload(
      older,
      bytes: olderBytes,
      staged: firstStaged,
      in: library,
      now: Date(timeIntervalSince1970: 1)
    )
    let secondStaged = try await stageDownload(olderBytes, in: library)

    let secondDownload = try await installDownload(
      older,
      bytes: olderBytes,
      staged: secondStaged,
      in: library,
      now: Date(timeIntervalSince1970: 2)
    )

    XCTAssertNotEqual(firstDownload.path, secondDownload.path)
    XCTAssertFalse(FileManager.default.fileExists(atPath: firstDownload.path))
    XCTAssertEqual(try Data(contentsOf: secondDownload), olderBytes)
    XCTAssertEqual(regularFileNames(under: olderFiles), [secondDownload.lastPathComponent])
    let reinstalled = try await attachmentStorage(library)
    XCTAssertEqual(reinstalled.cacheEntries.map(\.attachmentID), [older.attachmentID])
    XCTAssertEqual(reinstalled.cacheEntries.first?.fileURL.path, secondDownload.path)

    let newerStaged = try await stageDownload(newerBytes, in: library)
    let newerDownload = try await installDownload(
      newer,
      bytes: newerBytes,
      staged: newerStaged,
      in: library,
      maximumBytes: Int64(newerBytes.count),
      now: Date(timeIntervalSince1970: 3)
    )

    XCTAssertEqual(try Data(contentsOf: newerDownload), newerBytes)
    XCTAssertFalse(FileManager.default.fileExists(atPath: secondDownload.path))
    XCTAssertEqual(regularFileNames(under: olderFiles), [])
    let evicted = try await attachmentStorage(library)
    XCTAssertEqual(evicted.cacheEntries.map(\.attachmentID), [newer.attachmentID])
    XCTAssertEqual(
      Set(evicted.publications.map(\.metadata.attachmentID)),
      [older.attachmentID, newer.attachmentID]
    )
  }

  // MARK: Durable copy

  func testDurableCopySaveFailureRollsBackAndALaterCopyIsKeptOnce() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let snipID = try await addSnip(to: library)
    let bytes = Data("downloaded bytes kept for a local copy".utf8)
    let metadata = try await acceptRemoteAttachment(
      library,
      snipID: snipID,
      position: 0,
      fileName: "kept.txt",
      bytes: bytes
    )
    let staged = try await stageDownload(bytes, in: library)
    let cachedURL = try await installDownload(metadata, bytes: bytes, staged: staged, in: library)
    let durableURL = durableCopyURL(storeURL: storeURL, metadata: metadata)
    let failing = try failingLibrary(storeURL: storeURL)

    do {
      _ = try await failing.materializeCloudAttachmentForLocalCopy(
        namespaceKey: namespace,
        attachmentID: metadata.attachmentID
      )
      XCTFail("The injected save failure must abort the durable copy.")
    } catch is InjectedSaveFailure {}

    XCTAssertFalse(
      FileManager.default.fileExists(atPath: durableURL.deletingLastPathComponent().path)
    )
    let rolledBack = try await storedAttachment(library, metadata.attachmentID)
    XCTAssertTrue(rolledBack.attachment.relativePath.hasPrefix("CloudDownloads/"))
    XCTAssertEqual(try Data(contentsOf: cachedURL), bytes)

    let copied = try await library.materializeCloudAttachmentForLocalCopy(
      namespaceKey: namespace,
      attachmentID: metadata.attachmentID
    )

    XCTAssertTrue(copied)
    let durable = try await storedAttachment(library, metadata.attachmentID)
    XCTAssertFalse(durable.attachment.relativePath.hasPrefix("CloudDownloads/"))
    XCTAssertEqual(durable.url?.path, durableURL.path)
    XCTAssertEqual(try Data(contentsOf: durableURL), bytes)
    let storageAfterCopy = try await attachmentStorage(library)

    let copiedAgain = try await library.materializeCloudAttachmentForLocalCopy(
      namespaceKey: namespace,
      attachmentID: metadata.attachmentID
    )

    XCTAssertTrue(copiedAgain)
    let unchanged = try await storedAttachment(library, metadata.attachmentID)
    XCTAssertEqual(unchanged.attachment, durable.attachment)
    XCTAssertEqual(try Data(contentsOf: durableURL), bytes)
    let storageAfterSecondCopy = try await attachmentStorage(library)
    XCTAssertEqual(storageAfterSecondCopy, storageAfterCopy)
  }

  func testICloudDataResetSaveFailureRollsBackDurableCopiesAndKeepsPublications() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let snipID = try await addSnip(to: library)
    let firstBytes = Data("first downloaded attachment".utf8)
    let secondBytes = Data("second downloaded attachment".utf8)
    let first = try await acceptRemoteAttachment(
      library,
      snipID: snipID,
      position: 0,
      fileName: "first.txt",
      bytes: firstBytes
    )
    let second = try await acceptRemoteAttachment(
      library,
      snipID: snipID,
      position: 1,
      fileName: "second.txt",
      bytes: secondBytes
    )
    let firstStaged = try await stageDownload(firstBytes, in: library)
    let firstCache = try await installDownload(
      first,
      bytes: firstBytes,
      staged: firstStaged,
      in: library
    )
    let secondStaged = try await stageDownload(secondBytes, in: library)
    let secondCache = try await installDownload(
      second,
      bytes: secondBytes,
      staged: secondStaged,
      in: library
    )
    let removedRemotely = try await acceptRemoteAttachment(
      library,
      snipID: UUID(),
      position: 0,
      fileName: "removed.txt",
      bytes: Data("removed on another device".utf8)
    )
    try await commit(library, [.remoteMetadataDeleted(
      metadataIdentity: remoteMetadataIdentity(for: removedRemotely.attachmentID)
    )])
    let before = try await attachmentStorage(library)
    XCTAssertEqual(before.publications.count, 2)
    XCTAssertEqual(before.cleanups.count, 1)
    XCTAssertEqual(before.cacheEntries.count, 2)
    let failing = try failingLibrary(storeURL: storeURL)

    do {
      try await failing.promoteAvailableCloudAttachments(namespaceKey: namespace)
      XCTFail("The injected save failure must abort iCloud data reset recovery.")
    } catch is InjectedSaveFailure {}

    let afterFailure = try await attachmentStorage(library)
    XCTAssertEqual(afterFailure, before)
    for metadata in [first, second] {
      let durableDirectory = durableCopyURL(storeURL: storeURL, metadata: metadata)
        .deletingLastPathComponent()
      XCTAssertFalse(FileManager.default.fileExists(atPath: durableDirectory.path))
      let rolledBack = try await storedAttachment(library, metadata.attachmentID)
      XCTAssertTrue(rolledBack.attachment.relativePath.hasPrefix("CloudDownloads/"))
    }
    XCTAssertEqual(try Data(contentsOf: firstCache), firstBytes)
    XCTAssertEqual(try Data(contentsOf: secondCache), secondBytes)

    try await library.promoteAvailableCloudAttachments(namespaceKey: namespace)

    try await library.clearCloudSyncState(namespaceKey: namespace, afterReset: true)
    let isolated = try await attachmentStorage(library)
    XCTAssertTrue(isolated.publications.isEmpty)
    XCTAssertTrue(isolated.cleanups.isEmpty)
    XCTAssertTrue(isolated.cacheEntries.isEmpty)
    for (metadata, bytes) in [(first, firstBytes), (second, secondBytes)] {
      let kept = try await storedAttachment(library, metadata.attachmentID)
      XCTAssertFalse(kept.attachment.relativePath.hasPrefix("CloudDownloads/"))
      let keptURL = try XCTUnwrap(kept.url)
      XCTAssertEqual(keptURL.path, durableCopyURL(storeURL: storeURL, metadata: metadata).path)
      XCTAssertEqual(try Data(contentsOf: keptURL), bytes)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: firstCache.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: secondCache.path))
  }

  // MARK: Downloads while metadata waits to sync

  // CloudKit holds each payload below while its metadata waits to sync, so each case fails if
  // its reader goes back to requiring accepted metadata.

  func testTouchKeepsAVerifiedDownloadWhileTheMetadataWaitsToSync() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let bytes = Data("download touched while its metadata waits".utf8)
    let download = try await makeDownloadAwaitingMetadata(in: library, bytes: bytes)
    let touchedAt = Date(timeIntervalSince1970: 10)

    let touched = try await library.touchCloudAttachmentCache(
      namespaceKey: namespace,
      attachmentID: download.metadata.attachmentID,
      now: touchedAt
    )

    XCTAssertEqual(
      touched?.standardizedFileURL,
      download.cachedURL.standardizedFileURL,
      "Touch must return the verified download."
    )
    XCTAssertEqual(
      try? Data(contentsOf: download.cachedURL),
      bytes,
      "Touch must keep the cached bytes."
    )
    let storage = try await attachmentStorage(library)
    XCTAssertEqual(
      storage.cacheEntries.map(\.attachmentID),
      [download.metadata.attachmentID],
      "Touch must keep the cache entry."
    )
    XCTAssertEqual(
      storage.cacheEntries.first?.lastAccessedAt,
      touchedAt,
      "Touch must record the access."
    )
  }

  func testSweepKeepsAVerifiedDownloadWhileTheMetadataWaitsToSync() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let bytes = Data("download swept while its metadata waits".utf8)
    let download = try await makeDownloadAwaitingMetadata(in: library, bytes: bytes)

    try await library.sweepCloudAttachmentCache(namespaceKey: namespace, maximumBytes: 1_024)

    XCTAssertEqual(
      try? Data(contentsOf: download.cachedURL),
      bytes,
      "The sweep must keep the cached file."
    )
    let storage = try await attachmentStorage(library)
    XCTAssertEqual(
      storage.cacheEntries.map(\.attachmentID),
      [download.metadata.attachmentID],
      "The sweep must keep the cache entry."
    )
  }

  func testDurableCopyRecoversAnInvalidDurableFileWhileTheMetadataWaitsToSync() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let bytes = Data("durable copy damaged while its metadata waits".utf8)
    let download = try await makeDownloadAwaitingMetadata(in: library, bytes: bytes)
    let attachmentID = download.metadata.attachmentID
    let copied = try await library.materializeCloudAttachmentForLocalCopy(
      namespaceKey: namespace,
      attachmentID: attachmentID
    )
    XCTAssertTrue(copied, "The verified download must become the durable copy.")
    let durable = try await storedAttachment(library, attachmentID)
    XCTAssertFalse(
      durable.attachment.relativePath.hasPrefix("CloudDownloads/"),
      "The attachment must now point at its durable copy."
    )
    let durableURL = durableCopyURL(storeURL: storeURL, metadata: download.metadata)
    try FileManager.default.removeItem(at: durableURL)
    try Data(repeating: 0xA5, count: bytes.count).write(to: durableURL)

    await assertDurableCopyDefersToCloudKit(
      library,
      attachmentID,
      "An invalid durable file must be recoverable from CloudKit"
    )
  }

  func testDurableCopyRecoversAnUnresolvableCachePathWhileTheMetadataWaitsToSync() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let bytes = Data("cache path broken while its metadata waits".utf8)
    let download = try await makeDownloadAwaitingMetadata(in: library, bytes: bytes)
    let elsewhere = root.appendingPathComponent("elsewhere.txt")
    try bytes.write(to: elsewhere)
    try FileManager.default.removeItem(at: download.cachedURL)
    try FileManager.default.createSymbolicLink(
      at: download.cachedURL,
      withDestinationURL: elsewhere
    )

    await assertDurableCopyDefersToCloudKit(
      library,
      download.metadata.attachmentID,
      "A cache path that doesn't resolve must be recoverable from CloudKit"
    )

    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: durableCopyURL(storeURL: storeURL, metadata: download.metadata).path
      ),
      "The durable copy must not follow the link."
    )
  }

  func testDurableCopyRecoversCorruptCachedBytesWhileTheMetadataWaitsToSync() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let bytes = Data("cached bytes corrupted while its metadata waits".utf8)
    let download = try await makeDownloadAwaitingMetadata(in: library, bytes: bytes)
    try Data(repeating: 0xA5, count: bytes.count).write(to: download.cachedURL)

    await assertDurableCopyDefersToCloudKit(
      library,
      download.metadata.attachmentID,
      "Corrupt cached bytes must be recoverable from CloudKit"
    )

    let stored = try await storedAttachment(library, download.metadata.attachmentID)
    XCTAssertTrue(
      stored.attachment.relativePath.hasPrefix("CloudDownloads/"),
      "Corrupt cached bytes must not become the durable copy."
    )
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: durableCopyURL(storeURL: storeURL, metadata: download.metadata).path
      ),
      "Corrupt cached bytes must not be copied."
    )
  }

  // MARK: Defect regressions

  // DC1: a copy killed midway leaves a partial file at the durable destination. No stored
  // attachment references it, so after a restart it must not block keeping a local copy
  // (opt-out and account isolation's Keep Local Copy both prepare this way).
  func testInterruptedDurableCopyDoesNotBlockKeepingALocalCopyAfterRestart() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("store")
    let bytes = Data("bytes an interrupted durable copy only half wrote".utf8)
    let metadata: CloudAttachmentMetadataValue
    do {
      let library = try SwiftDataSnipLibrary(storeURL: storeURL)
      metadata = try await makeDownloadedAttachment(
        in: library,
        fileName: "interrupted.txt",
        bytes: bytes
      )
    }
    let durableURL = durableCopyURL(storeURL: storeURL, metadata: metadata)
    try seedInterruptedDurableCopy(at: durableURL, bytes: bytes)
    let reopened = try SwiftDataSnipLibrary(storeURL: storeURL)

    do {
      let isReady = try await reopened.materializeCloudAttachmentForLocalCopy(
        namespaceKey: namespace, attachmentID: metadata.attachmentID)
      XCTAssertTrue(isReady)
    } catch {
      return XCTFail(
        "A partial file from an interrupted durable copy must not block keeping a local copy: \(error)"
      )
    }

    XCTAssertEqual(try Data(contentsOf: durableURL), bytes)
    let durable = try await storedAttachment(reopened, metadata.attachmentID)
    XCTAssertEqual(durable.url?.path, durableURL.path)
  }

  // DC1 through iCloud data reset recovery, which makes the same durable copy before it
  // clears the namespace.
  func testInterruptedDurableCopyDoesNotBlockICloudDataResetRecoveryAfterRestart() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("store")
    let bytes = Data("bytes an interrupted durable copy only half wrote".utf8)
    let metadata: CloudAttachmentMetadataValue
    do {
      let library = try SwiftDataSnipLibrary(storeURL: storeURL)
      metadata = try await makeDownloadedAttachment(
        in: library,
        fileName: "interrupted.txt",
        bytes: bytes
      )
    }
    let durableURL = durableCopyURL(storeURL: storeURL, metadata: metadata)
    try seedInterruptedDurableCopy(at: durableURL, bytes: bytes)
    let reopened = try SwiftDataSnipLibrary(storeURL: storeURL)

    do {
      try await reopened.promoteAvailableCloudAttachments(namespaceKey: namespace)
      try await reopened.clearCloudSyncState(namespaceKey: namespace, afterReset: true)
    } catch {
      return XCTFail(
        "A partial file from an interrupted durable copy must not block iCloud data reset recovery: \(error)"
      )
    }

    XCTAssertEqual(try Data(contentsOf: durableURL), bytes)
    let durable = try await storedAttachment(reopened, metadata.attachmentID)
    XCTAssertEqual(durable.url?.path, durableURL.path)
    let recovered = try await attachmentStorage(reopened)
    XCTAssertTrue(recovered.publications.isEmpty)
  }

  // Guard for the DC1 fix: an invalid file that a stored attachment references holds that
  // attachment's bytes, so the durable copy must still refuse and leave it alone.
  func testDurableCopyRefusesAnInvalidDestinationThatAnotherAttachmentReferences() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let bytes = Data("downloaded bytes that must not replace another attachment".utf8)
    let metadata = try await makeDownloadedAttachment(
      in: library,
      fileName: "shared.txt",
      bytes: bytes
    )
    let durableURL = durableCopyURL(storeURL: storeURL, metadata: metadata)
    let referencedBytes = Data("bytes another attachment owns".utf8)
    try FileManager.default.createDirectory(
      at: durableURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try referencedBytes.write(to: durableURL)
    let referencingID = UUID()
    _ = try await library.perform(
      .restore(snips: [Snip(
        content: "references the durable destination",
        origin: .quickEntry,
        attachments: [SnipAttachment(
          id: referencingID,
          fileName: metadata.fileName,
          relativePath: "\(metadata.attachmentID.uuidString)/\(metadata.fileName)",
          contentType: "text/plain",
          byteCount: Int64(referencedBytes.count)
        )]
      )]),
      sortedBy: .manual
    )
    let referencing = try await storedAttachment(library, referencingID)
    XCTAssertEqual(referencing.url?.path, durableURL.path)
    let before = try await attachmentStorage(library)

    do {
      _ = try await library.materializeCloudAttachmentForLocalCopy(
        namespaceKey: namespace,
        attachmentID: metadata.attachmentID
      )
      XCTFail("The durable copy must not replace bytes another attachment references.")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .attachmentCopyFailed)
    }

    XCTAssertEqual(try Data(contentsOf: durableURL), referencedBytes)
    let downloaded = try await storedAttachment(library, metadata.attachmentID)
    XCTAssertTrue(downloaded.attachment.relativePath.hasPrefix("CloudDownloads/"))

    do {
      try await library.promoteAvailableCloudAttachments(namespaceKey: namespace)
      XCTFail("iCloud data reset recovery must not replace bytes another attachment references.")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .attachmentCopyFailed)
    }

    XCTAssertEqual(try Data(contentsOf: durableURL), referencedBytes)
    let afterRecovery = try await attachmentStorage(library)
    XCTAssertEqual(afterRecovery, before)
  }

  // Guard for the DC1 fix: on a case-insensitive volume, a stored path that differs only in
  // letter case names the same file. The check compares strings, so it refuses on any volume.
  func testDurableCopyRefusesADestinationReferencedInAnotherLetterCase() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let bytes = Data("downloaded bytes that must not replace a differently cased reference".utf8)
    let metadata = try await makeDownloadedAttachment(
      in: library,
      fileName: "shared.txt",
      bytes: bytes
    )
    let destinationPath = "\(metadata.attachmentID.uuidString)/\(metadata.fileName)"
    let referencePath = destinationPath.uppercased()
    XCTAssertNotEqual(referencePath, destinationPath)
    let referencedBytes = Data("bytes another attachment owns".utf8)
    let referencingID = UUID()
    _ = try await library.perform(
      .restore(snips: [Snip(
        content: "references the durable destination in another letter case",
        origin: .quickEntry,
        attachments: [SnipAttachment(
          id: referencingID,
          fileName: metadata.fileName,
          relativePath: referencePath,
          contentType: "text/plain",
          byteCount: Int64(referencedBytes.count)
        )]
      )]),
      sortedBy: .manual
    )
    let referencing = try await storedAttachment(library, referencingID)
    XCTAssertEqual(referencing.attachment.relativePath, referencePath)
    let durableURL = durableCopyURL(storeURL: storeURL, metadata: metadata)
    try FileManager.default.createDirectory(
      at: durableURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try referencedBytes.write(to: durableURL)
    let before = try await attachmentStorage(library)

    do {
      _ = try await library.materializeCloudAttachmentForLocalCopy(
        namespaceKey: namespace,
        attachmentID: metadata.attachmentID
      )
      XCTFail("The durable copy must not replace a differently cased reference.")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .attachmentCopyFailed)
    }

    XCTAssertEqual(try Data(contentsOf: durableURL), referencedBytes)
    let downloaded = try await storedAttachment(library, metadata.attachmentID)
    XCTAssertTrue(downloaded.attachment.relativePath.hasPrefix("CloudDownloads/"))

    do {
      try await library.promoteAvailableCloudAttachments(namespaceKey: namespace)
      XCTFail("iCloud data reset recovery must not replace a differently cased reference.")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .attachmentCopyFailed)
    }

    XCTAssertEqual(try Data(contentsOf: durableURL), referencedBytes)
    let afterRecovery = try await attachmentStorage(library)
    XCTAssertEqual(afterRecovery, before)
  }

  // DC2 invariant: an accepted payload releases its queued upload copy. Adopting remote
  // metadata whose hash matches the local bytes is the path that skips this today.
  func testAcceptedPayloadReleasesItsQueuedUploadCopy() async throws {
    let fixture = try await makeLocalAttachmentFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pending = fixture.publication
    let queuedUpload = try XCTUnwrap(pending.sourceURL)
    let remotePayload = CloudTextStorageIdentity(
      zoneName: "payload",
      ownerName: "owner",
      recordName: UUID().uuidString.lowercased()
    )
    XCTAssertNotEqual(remotePayload, pending.metadata.payloadIdentity)
    try await commit(fixture.library, [.remoteMetadataAccepted(
      metadata: CloudAttachmentMetadataValue(
        attachmentID: pending.metadata.attachmentID,
        snipID: pending.metadata.snipID,
        position: pending.metadata.position,
        fileName: pending.metadata.fileName,
        contentType: pending.metadata.contentType,
        byteCount: pending.metadata.byteCount,
        sha256: pending.metadata.sha256,
        payloadIdentity: remotePayload
      ),
      metadataIdentity: pending.metadataIdentity,
      shadowData: Data("remote-metadata-shadow".utf8),
      systemFields: Data("remote-metadata-fields".utf8)
    )])

    try await reconcile(fixture.library)

    let adoptedStorage = try await attachmentStorage(fixture.library)
    let adopted = try XCTUnwrap(adoptedStorage.publications.first)
    XCTAssertEqual(adopted.metadata.payloadIdentity, remotePayload)
    XCTAssertTrue(adopted.payloadAccepted)
    XCTAssertTrue(adopted.metadataAccepted)
    XCTAssertNotNil(adopted.localSourceURL)
    XCTAssertNil(adopted.sourceURL, "An accepted payload must not keep a queued upload.")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: queuedUpload.deletingLastPathComponent().path),
      "The queued upload copy must not outlive the payload's acceptance."
    )
  }

  /// A snip whose only attachment is a remote one with verified bytes in the download cache.
  private func makeDownloadedAttachment(
    in library: SwiftDataSnipLibrary,
    fileName: String,
    bytes: Data
  ) async throws -> CloudAttachmentMetadataValue {
    let snipID = try await addSnip(to: library)
    let metadata = try await acceptRemoteAttachment(
      library,
      snipID: snipID,
      position: 0,
      fileName: fileName,
      bytes: bytes
    )
    let staged = try await stageDownload(bytes, in: library)
    _ = try await installDownload(metadata, bytes: bytes, staged: staged, in: library)
    let downloaded = try await storedAttachment(library, metadata.attachmentID)
    XCTAssertTrue(downloaded.attachment.relativePath.hasPrefix("CloudDownloads/"))
    return metadata
  }

  /// A remote attachment with verified bytes in the download cache whose metadata save then
  /// conflicted, so CloudKit holds its payload while its metadata waits to sync.
  private func makeDownloadAwaitingMetadata(
    in library: SwiftDataSnipLibrary,
    bytes: Data
  ) async throws -> (metadata: CloudAttachmentMetadataValue, cachedURL: URL) {
    let snipID = try await addSnip(to: library)
    let metadata = try await acceptRemoteAttachment(
      library,
      snipID: snipID,
      position: 0,
      fileName: "pending.txt",
      bytes: bytes
    )
    let staged = try await stageDownload(bytes, in: library)
    let cachedURL = try await installDownload(metadata, bytes: bytes, staged: staged, in: library)
    let published = try await attachmentStorage(library)
    let revision = try XCTUnwrap(published.publications.first(where: {
      $0.metadata.attachmentID == metadata.attachmentID
    })).revision
    try await commit(library, [.metadataConflict(
      attachmentID: metadata.attachmentID,
      expectedRevision: revision,
      shadowData: Data("conflicting-metadata-shadow".utf8),
      systemFields: Data("conflicting-metadata-fields".utf8)
    )])
    let pending = try await attachmentStorage(library)
    let publication = try XCTUnwrap(pending.publications.first(where: {
      $0.metadata.attachmentID == metadata.attachmentID
    }))
    XCTAssertTrue(publication.payloadAccepted, "CloudKit must hold the payload.")
    XCTAssertFalse(publication.metadataAccepted, "The metadata must wait to sync.")
    XCTAssertNil(publication.localSourceURL, "This device must hold only the download.")
    XCTAssertEqual(pending.cacheEntries.count, 1, "The download must stay cached.")
    return (metadata, cachedURL)
  }

  /// Asserts that the durable copy reports bytes it can't use here as recoverable from CloudKit
  /// instead of failing.
  private func assertDurableCopyDefersToCloudKit(
    _ library: SwiftDataSnipLibrary,
    _ attachmentID: UUID,
    _ message: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async {
    do {
      let ready = try await library.materializeCloudAttachmentForLocalCopy(
        namespaceKey: namespace,
        attachmentID: attachmentID
      )
      XCTAssertFalse(ready, "\(message).", file: file, line: line)
    } catch {
      XCTFail("\(message): \(error)", file: file, line: line)
    }
  }

  private func stageDownload(_ bytes: Data, in library: SwiftDataSnipLibrary) async throws -> URL {
    let stagingRoot = try await library.cloudAttachmentStagingRoot(namespaceKey: namespace)
    let staged = stagingRoot.appendingPathComponent("\(UUID().uuidString.lowercased())/payload")
    try FileManager.default.createDirectory(
      at: staged.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try bytes.write(to: staged)
    return staged
  }

  private func installDownload(
    _ metadata: CloudAttachmentMetadataValue,
    bytes: Data,
    staged: URL,
    in library: SwiftDataSnipLibrary,
    maximumBytes: Int64 = 1_024,
    now: Date = .distantPast
  ) async throws -> URL {
    try await library.installCloudAttachmentDownload(
      namespaceKey: namespace,
      attachmentID: metadata.attachmentID,
      expectedPayloadIdentity: metadata.payloadIdentity,
      expectedField: "asset",
      download: CloudAttachmentCacheDownload(
        payloadIdentity: metadata.payloadIdentity,
        field: "asset",
        fileURL: staged,
        byteCount: Int64(bytes.count),
        sha256: Data(SHA256.hash(data: bytes))
      ),
      maximumBytes: maximumBytes,
      now: now
    )
  }

  private func storedAttachment(
    _ library: SwiftDataSnipLibrary,
    _ attachmentID: UUID
  ) async throws -> (attachment: SnipAttachment, url: URL?) {
    let local = try await library.checkedSnapshot(sortedBy: .manual)
    let attachment = try XCTUnwrap(
      local.snips.flatMap(\.attachments).first(where: { $0.id == attachmentID })
    )
    return (attachment, local.attachmentURLs[attachmentID])
  }

  /// The cache directory that holds an attachment's installed download files.
  private func cacheFilesDirectory(
    _ library: SwiftDataSnipLibrary,
    attachmentID: UUID
  ) async throws -> URL {
    try await library.cloudAttachmentStagingRoot(namespaceKey: namespace)
      .deletingLastPathComponent()
      .appendingPathComponent("Files", isDirectory: true)
      .appendingPathComponent(attachmentID.uuidString.lowercased(), isDirectory: true)
  }

  /// The durable destination rule in `copyCloudAttachmentToDurableStorage`.
  private func durableCopyURL(storeURL: URL, metadata: CloudAttachmentMetadataValue) -> URL {
    SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
      .appendingPathComponent(metadata.attachmentID.uuidString, isDirectory: true)
      .appendingPathComponent(metadata.fileName, isDirectory: false)
  }

  private func seedInterruptedDurableCopy(at url: URL, bytes: Data) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try bytes.prefix(bytes.count / 2).write(to: url)
  }

  private func regularFileNames(under directory: URL) -> [String] {
    guard let enumerator = FileManager.default.enumerator(
      at: directory,
      includingPropertiesForKeys: [.isRegularFileKey]
    ) else { return [] }
    var names: [String] = []
    for case let url as URL in enumerator
    where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
      names.append(url.lastPathComponent)
    }
    return names.sorted()
  }
}
