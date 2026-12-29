#if DEBUG
import CloudKit
import Foundation
import SnipSnapCore
@testable import SnipSnapCloud
import SnipSnapPersistence
import XCTest

@MainActor
final class CloudWebDevelopmentContractTests: XCTestCase {
  func testTwoIndependentStoresTransferTextAndFileAndConfirmDeletion() async throws {
    let collection = CloudWebTestCollection(id: UUID(), account: "additional")
    let network = TestDatabase(collection: collection)
    let store = WebStore()
    let login = try CloudWebLogin(container: "iCloud.example", environment: "development",
      apiToken: "fixture", bundleID: "example", network: network, store: store)
    let writer = login.session(id: collection.id, account: collection.account)
    try await writer.install(login.authenticate(token: "test"))
    try await collection.exercise(write: true, client: writer)

    let reader = login.session(id: collection.id, account: collection.account)
    try await reader.verify()
    try await collection.exercise(write: false, client: reader)
    let downloads = await network.downloadCount
    XCTAssertGreaterThan(downloads, 0)
    try await collection.cleanup(client: reader)
    let remaining = await network.zones
    XCTAssertTrue(remaining.isEmpty)
    try await reader.remove()
    XCTAssertEqual(store.count, 0)
  }

  func testOneRetryAfterSetupFailureUploadsLocalTextAndFileWithoutPolling() async throws {
    let collection = CloudWebTestCollection(id: UUID(), account: "additional")
    let network = TestDatabase(collection: collection)
    let login = try CloudWebLogin(container: "iCloud.example", environment: "development",
      apiToken: "fixture", bundleID: "example", network: network, store: WebStore())
    let writer = login.session(id: UUID(), account: collection.account)
    try await writer.install(login.authenticate(token: "writer"))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try LibraryAccount(
      entry: .init(id: UUID(), account: collection.account, name: "Writer"), rootURL: root,
      cacheRootURL: nil, shareImports: nil, client: writer, control: collection.control,
      fixedDescriptor: collection.descriptor
    )
    defer { account.disconnect() }

    await network.setQuotaExceeded(true)
    await account.refresh()
    XCTAssertEqual(account.settings.mode, .localOnly)
    XCTAssertEqual(account.settings.state, .failed(.iCloudStorageFull))
    XCTAssertTrue(account.canSyncNow)
    let url = root.appendingPathComponent("attachment.bin")
    try collection.bytes.write(to: url)
    _ = try await account.assembly.library.perform(.add(
      content: collection.text, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
      attachmentURLs: [url], requestID: collection.id, now: Date()
    ), sortedBy: .manual)

    await network.setQuotaExceeded(false)
    await account.retry()
    XCTAssertEqual(account.settings.mode, .iCloudSync)
    XCTAssertEqual(account.settings.state, .ready)
    let reader = login.session(id: UUID(), account: collection.account)
    try await reader.install(login.authenticate(token: "reader"))
    try await collection.exercise(write: false, client: reader)
  }

  func testFailedSendStillRefreshesFetchedSnipsAndKeepsTheErrorUntilRetry() async throws {
    let collection = CloudWebTestCollection(id: UUID(), account: "additional")
    let network = TestDatabase(collection: collection)
    let login = try CloudWebLogin(container: "iCloud.example", environment: "development",
      apiToken: "fixture", bundleID: "example", network: network, store: WebStore())
    let reader = login.session(id: UUID(), account: collection.account)
    let writer = login.session(id: UUID(), account: collection.account)
    try await reader.install(login.authenticate(token: "reader"))
    try await writer.install(login.authenticate(token: "writer"))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try LibraryAccount(
      entry: .init(id: UUID(), account: collection.account, name: "Reader"), rootURL: root,
      cacheRootURL: nil, shareImports: nil, client: reader, control: collection.control,
      fixedDescriptor: collection.descriptor
    )
    defer { account.disconnect() }
    let ready = await account.refresh()
    XCTAssertTrue(ready)
    try await collection.exercise(write: true, client: writer)
    let library = account.assembly.library
    _ = try await library.perform(.add(content: "Unsent", origin: .quickEntry, source: nil,
      listID: SnipList.inboxID, attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
    var visible: Set<String> = []
    account.onReload = { _ in
      if let snapshot = try? await library.checkedSnapshot(sortedBy: .manual) {
        visible = Set(snapshot.snips.map(\.content))
      }
    }
    await network.setQuotaExceeded(true)
    let settled = await account.refresh()
    XCTAssertFalse(settled)
    XCTAssertEqual(visible, [collection.text, "Unsent"])
    XCTAssertEqual(account.settings.state, .failed(.iCloudStorageFull))
    await network.setQuotaExceeded(false)
    await account.refresh()
    XCTAssertEqual(account.settings.state, .failed(.iCloudStorageFull))
    XCTAssertTrue(account.canSyncNow)
    await account.settings.performExplicitSync {
      XCTAssertFalse(account.canSyncNow)
    }
    let recovered = await account.refresh(retry: true)
    XCTAssertTrue(recovered)
    XCTAssertEqual(account.settings.state, .ready)
  }

  func testDownloadAppearsWhileAnUploadInTheSameSyncIsStillRunning() async throws {
    let fixture = try await downloadFixture()
    let upload = CloudKitCallStall()
    defer { upload.release() }
    await fixture.network.stallNextRequest(to: "/records/modify", upload)
    let sync = Task { await fixture.account.refresh() }
    let uploading = await upload.waitUntilEntered(within: .seconds(5))
    XCTAssertTrue(uploading)

    let appeared = await poll(within: .seconds(5)) { @Sendable in await fixture.reloads.visible.contains(fixture.text) }
    XCTAssertTrue(appeared, "The download must appear while the upload is held")
    XCTAssertEqual(fixture.reloads.visible, [fixture.text, "Unsent"])

    upload.release()
    let settled = await sync.value
    XCTAssertTrue(settled)
  }

  func testNothingReloadsWhenAnAccountDisconnectsDuringAnUpload() async throws {
    let fixture = try await downloadFixture()
    let upload = CloudKitCallStall()
    defer { upload.release() }
    await fixture.network.stallNextRequest(to: "/records/modify", upload)
    let sync = Task { await fixture.account.refresh() }
    let uploading = await upload.waitUntilEntered(within: .seconds(5))
    XCTAssertTrue(uploading)
    let appeared = await poll(within: .seconds(5)) { @Sendable in await fixture.reloads.count == 1 }
    XCTAssertTrue(appeared, "The download must reload the library once before the upload ends")
    let before = fixture.reloads.count

    fixture.account.disconnect()
    upload.release()
    _ = await sync.value
    await fixture.account.waitForDisconnect()
    let reloaded = await poll(within: .milliseconds(200)) { @Sendable in await fixture.reloads.count > before }
    XCTAssertFalse(reloaded)
  }

  func testNothingReloadsWhenAnAccountDisconnectsDuringADownload() async throws {
    let fixture = try await downloadFixture()
    let download = CloudKitCallStall()
    defer { download.release() }
    await fixture.network.stallNextRequest(to: "/changes/zone", download)
    let sync = Task { await fixture.account.refresh() }
    let downloading = await download.waitUntilEntered(within: .seconds(5))
    XCTAssertTrue(downloading)

    fixture.account.disconnect()
    download.release()
    _ = await sync.value
    await fixture.account.waitForDisconnect()
    let reloaded = await poll(within: .milliseconds(200)) { @Sendable in await fixture.reloads.count > 0 }
    XCTAssertFalse(reloaded)
    let saved = try await fixture.account.assembly.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertTrue(saved.snips.map(\.content).contains(fixture.text), "The download itself must still be saved")
  }

  /// The same store can be opened again once this wait ends.
  func testDisconnectWaitsForAReloadThatADownloadAlreadyStarted() async throws {
    let fixture = try await downloadFixture()
    let upload = CloudKitCallStall()
    let reload = CloudKitCallStall()
    defer {
      upload.release()
      reload.release()
    }
    fixture.account.onDownload = { await reload.enter() }
    await fixture.network.stallNextRequest(to: "/records/modify", upload)
    let sync = Task { await fixture.account.refresh() }
    let reloading = await reload.waitUntilEntered(within: .seconds(5))
    XCTAssertTrue(reloading)

    fixture.account.disconnect()
    upload.release()
    _ = await sync.value
    let disconnected = TaskEndMark()
    let waiting = Task {
      await fixture.account.waitForDisconnect()
      disconnected.set()
    }
    let endedEarly = await disconnected.wait(within: .milliseconds(200))
    XCTAssertFalse(endedEarly, "The old library is still being read")

    reload.release()
    await waiting.value
  }

  private struct DownloadFixture {
    let account: LibraryAccount
    let network: TestDatabase
    let reloads: ReloadRecorder
    let text: String
  }

  /// A connected account with one snip to download, one to upload, and every reload recorded.
  private func downloadFixture() async throws -> DownloadFixture {
    let collection = CloudWebTestCollection(id: UUID(), account: "additional")
    let network = TestDatabase(collection: collection)
    let login = try CloudWebLogin(container: "iCloud.example", environment: "development",
      apiToken: "fixture", bundleID: "example", network: network, store: WebStore())
    let reader = login.session(id: UUID(), account: collection.account)
    let writer = login.session(id: UUID(), account: collection.account)
    try await reader.install(login.authenticate(token: "reader"))
    try await writer.install(login.authenticate(token: "writer"))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let account = try LibraryAccount(
      entry: .init(id: UUID(), account: collection.account, name: "Reader"), rootURL: root,
      cacheRootURL: nil, shareImports: nil, client: reader, control: collection.control,
      fixedDescriptor: collection.descriptor
    )
    addTeardownBlock { @MainActor in
      account.disconnect()
      await account.waitForDisconnect()
      try? FileManager.default.removeItem(at: root)
    }
    let ready = await account.refresh()
    XCTAssertTrue(ready)
    try await collection.exercise(write: true, client: writer)
    let library = account.assembly.library
    _ = try await library.perform(.add(content: "Unsent", origin: .quickEntry, source: nil,
      listID: SnipList.inboxID, attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
    let reloads = ReloadRecorder(library)
    account.onReload = { _ in await reloads.reload() }
    account.onDownload = { await reloads.reload() }
    return DownloadFixture(account: account, network: network, reloads: reloads, text: collection.text)
  }

  func testAReloadedAccountReadsItsScopeWithItsSnips() async throws {
    let collection = CloudWebTestCollection(id: UUID(), account: "additional")
    let login = try CloudWebLogin(container: "iCloud.example", environment: "development",
      apiToken: "fixture", bundleID: "example", network: TestDatabase(collection: collection), store: WebStore())
    let client = login.session(id: UUID(), account: collection.account)
    try await client.install(login.authenticate(token: "reader"))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try LibraryAccount(
      entry: .init(id: UUID(), account: collection.account, name: "Reader"), rootURL: root,
      cacheRootURL: nil, shareImports: nil, client: client, control: collection.control,
      fixedDescriptor: collection.descriptor
    )
    defer { account.disconnect() }
    var reloaded: UnreadSnipLibrary?
    account.onReload = { if let library = $0 { reloaded = library } }
    let ready = await account.refresh()
    XCTAssertTrue(ready)
    let library = try XCTUnwrap(reloaded)
    let first = try await library.read(.manual)
    XCTAssertNotNil(account.recoveryScope)
    XCTAssertEqual(first.recoveryScope, account.recoveryScope)

    let next = CloudCollectionDescriptor.fresh(ownerName: "next")
      .namespace(cloudScope: "private", accountLineage: "next").binding
    try await XCTUnwrap(account.assembly.syncModeStore).persistence.seedEmptyActiveStore(namespace: next)

    let second = try await library.read(.manual)
    XCTAssertEqual(second.recoveryScope, SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: next))
  }

  func testUnknownRecordIsNotEvidenceOfZoneRemoval() async throws {
    let collection = CloudWebTestCollection(id: UUID(), account: "additional")
    let missingRecord = CloudWebTestClient(Array(repeating: #"{"records":[{"serverErrorCode":"UNKNOWN_ITEM"}]}"#,
                                                 count: 6))
    do {
      try await collection.cleanup(client: missingRecord)
      XCTFail("Missing record incorrectly confirmed zone deletion")
    } catch {}
    let requests = await missingRecord.calls
    XCTAssertTrue(requests.contains { $0.0 == .lookupRecords })
    for (_, data) in requests {
      let body = try XCTUnwrap(String(data: data, encoding: .utf8))
      XCTAssertTrue(body.contains(collection.prefix))
      XCTAssertFalse(body.contains("SnipSnapControl"))
    }
  }
}

@MainActor
private final class ReloadRecorder {
  private let library: any SnipLibrary
  private(set) var visible: Set<String> = []
  private(set) var count = 0

  init(_ library: any SnipLibrary) { self.library = library }

  func reload() async {
    count += 1
    guard let snapshot = try? await library.checkedSnapshot(sortedBy: .manual) else { return }
    visible = Set(snapshot.snips.map(\.content))
  }
}

/// A small private database for the signed runner's account-free check. Each
/// endpoint checks the run's zone boundary and the server's change tag.
private actor TestDatabase: CloudWebNetworking {
  typealias Object = [String: Any]
  private let collection: CloudWebTestCollection
  private var changes: [String: [Object]] = [:]
  private var files: [String: Data] = [:]
  var zones: Set<String> { Set(changes.keys) }
  private(set) var downloadCount = 0
  private var quotaExceeded = false

  private var stalled: (path: String, stall: CloudKitCallStall)?

  func setQuotaExceeded(_ value: Bool) { quotaExceeded = value }

  func stallNextRequest(to path: String, _ stall: CloudKitCallStall) { stalled = (path, stall) }

  init(collection: CloudWebTestCollection) { self.collection = collection }

  func send(_ request: URLRequest, file: URL?) async throws -> (Data, URLResponse) {
    let url = try XCTUnwrap(request.url)
    if let stalled, url.path.hasSuffix(stalled.path) {
      self.stalled = nil
      await stalled.stall.enter()
    }
    func response(_ body: Object, _ status: Int = 200) throws -> (Data, URLResponse) {
      (try JSONSerialization.data(withJSONObject: body),
       HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    if let file {
      let bytes = try Data(contentsOf: file)
      files[url.lastPathComponent] = bytes
      return try response(["singleFile": ["size": bytes.count, "fileChecksum": "test",
        "referenceChecksum": "test", "wrappingKey": "test", "receipt": "test"] as Object])
    }
    guard let data = request.httpBody else {
      XCTAssertTrue(url.path.hasSuffix("/public/users/caller"))
      return try response(["userRecordName": collection.account])
    }
    let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? Object)
    let operation = (body["operations"] as? [Object])?.first
    let target = (body["zones"] as? [Object])?.first ?? (operation?["zone"] as? Object) ?? body
    let zoneID = try XCTUnwrap(target["zoneID"] as? [String: String])
    let zone = try XCTUnwrap(zoneID["zoneName"])
    let allowed = collection.descriptor.zones.union([collection.control.zone])
    XCTAssertTrue(allowed.contains { $0.name == zone })
    if url.path.hasSuffix("/zones/modify") {
      if quotaExceeded && zone == collection.control.zone.name {
        return try response(["serverErrorCode": "QUOTA_EXCEEDED"], 403)
      }
      if operation?["operationType"] as? String == "delete" { changes[zone] = nil }
      else if changes[zone] == nil { changes[zone] = [] }
      return try response(["zones": [["zoneID": zoneID]]])
    }
    guard let history = changes[zone] else { return try response(["serverErrorCode": "ZONE_NOT_FOUND"], 404) }
    if url.path.hasSuffix("/changes/zone") {
      let offset = (target["syncToken"] as? String).flatMap(Int.init) ?? 0
      return try response(["zones": [["zoneID": zoneID, "records": Array(history.dropFirst(offset)),
        "syncToken": String(history.count), "moreComing": false] as Object]])
    }
    let targetRecord = (operation?["record"] as? Object) ?? (body["records"] as? [Object])?.first
      ?? (body["tokens"] as? [Object])?.first
    var record = try XCTUnwrap(targetRecord)
    let name = try XCTUnwrap(record["recordName"] as? String)
    let current = history.last { $0["recordName"] as? String == name }
    if url.path.hasSuffix("/assets/upload") {
      return try response(["tokens": [["url": "https://upload.icloud-content.com/\(name)"]]])
    }
    if url.path.hasSuffix("/records/lookup") {
      let missing: Object = ["recordName": name, "serverErrorCode": "UNKNOWN_ITEM"]
      return try response(["records": [current ?? missing]])
    }
    XCTAssertTrue(url.path.hasSuffix("/records/modify"))
    if quotaExceeded && record["recordType"] as? String == "Snip" {
      return try response(["serverErrorCode": "QUOTA_EXCEEDED"], 403)
    }
    XCTAssertEqual(record["recordChangeTag"] as? String, current?["recordChangeTag"] as? String)
    if operation?["operationType"] as? String == "delete" {
      record["deleted"] = true
    } else if record["recordType"] as? String == "AttachmentPayload" {
      var fields = try XCTUnwrap(record["fields"] as? [String: Object])
      let bytes = try XCTUnwrap(files[name])
      fields["payload"] = ["value": ["downloadURL": "https://download.icloud-content.com/\(name)",
                                     "size": bytes.count] as Object]
      record["fields"] = fields
    }
    record["recordChangeTag"] = String(history.count + 1)
    changes[zone, default: []].append(record)
    return try response(["records": [record]])
  }

  func download(_ request: URLRequest) throws -> (URL, URLResponse) {
    let url = try XCTUnwrap(request.url)
    let data = try XCTUnwrap(files[url.lastPathComponent])
    let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try data.write(to: destination)
    downloadCount += 1
    return (destination, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
  }
}
#endif
