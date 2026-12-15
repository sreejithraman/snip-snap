#if DEBUG
import CloudKit
import Foundation
import SnipSnapCore

/// Derive all test data and zones from a run ID. The second host has no local
/// library and must restore the session from the same Keychain as the app.
struct CloudWebTestCollection: Codable, Sendable {
  let id: UUID
  let account: String

  var prefix: String { "snipsnap-web-contract-" + id.uuidString.lowercased() }
  private func zone(_ suffix: String) -> CloudZoneID {
    CloudZoneID(name: prefix + "-" + suffix, ownerName: CKCurrentUserDefaultName)
  }
  var control: CloudRecordID { CloudRecordID(zone: zone("control"), name: "active-collection") }
  var descriptor: CloudCollectionDescriptor {
    CloudCollectionDescriptor(generation: id, metadataZone: zone("metadata"), payloadZone: zone("payload"))
  }

  var text: String { "Snip Snap ☁️\n" + id.uuidString }
  var bytes: Data {
    let header = Data(id.uuidString.utf8)
    return header + Data((header.count..<8192).map { UInt8($0 % 251) })
  }

  @MainActor
  func exercise(write: Bool, client: CloudWebSession) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try LibraryAccount(
      entry: .init(id: id, account: account, name: "Cloud Dev"), rootURL: root,
      cacheRootURL: root.appendingPathComponent("cache", isDirectory: true), shareImports: nil,
      client: client, control: control, fixedDescriptor: descriptor
    )
    defer { library.disconnect() }
    try await synchronize(library, stage: "Enable")
    let original = try await library.assembly.library.checkedSnapshot(sortedBy: .manual)
    if write {
      guard original.snips.isEmpty else { throw Failure("Expected a new collection") }
      let url = root.appendingPathComponent("attachment.bin")
      try bytes.write(to: url)
      _ = try await library.assembly.library.perform(.add(
        content: text, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
        attachmentURLs: [url], requestID: id, now: Date()
      ), sortedBy: .manual)
      try await synchronize(library, stage: "Write")
      return
    }

    guard original.snips.count == 1, let snip = original.snips.first, snip.content == text,
          snip.attachments.count == 1, let attachment = snip.attachments.first,
          attachment.fileName == "attachment.bin", attachment.byteCount == bytes.count,
          let handler = library.syncHandler else { throw Failure("Text or attachment metadata mismatch") }
    let file = try await handler.prepareSyncedAttachment(attachment.id, for: .export)
    guard try Data(contentsOf: file) == bytes else { throw Failure("Attachment bytes differ") }
    print("Cloud Dev web contract matched text, metadata and all \(bytes.count) bytes")
    let check = CloudWebRecordTransport(client: client,
      namespace: descriptor.namespace(cloudScope: "private", accountLineage: account),
      metadataZone: descriptor.metadataZone)
    try await check.start(state: nil)
    let before = try await check.fetch(scope: .all)
    let metadata = try before.items.compactMap { item -> (CloudRecordID, CloudRecordID)? in
      guard case .record(let record) = item, record.recordType == CloudAttachmentRecordCodec.metadataRecordType
      else { return nil }
      let value = try CloudAttachmentRecordCodec.metadata(
        from: record, metadataZone: descriptor.metadataZone, payloadZone: descriptor.payloadZone
      )
      guard value.attachmentID == attachment.id else { return nil }
      return (record.id, CloudAttachmentRecordCodec.recordID(value.payloadIdentity))
    }
    guard metadata.count == 1, let (metadataID, payloadID) = metadata.first else {
      throw Failure("Missing published attachment")
    }
    _ = try await library.assembly.library.perform(.delete(ids: [snip.id]), sortedBy: .manual)
    try await synchronize(library, stage: "Delete")
    for record in [CloudRecordID.snip(snip.id, in: descriptor.metadataZone), metadataID, payloadID] {
      guard try await check.fetchRecord(record, fields: ["schemaVersion"]) == nil else {
        throw Failure("Deleted record still present")
      }
    }
    await check.reset()
    try await check.start(state: nil)
    let fetched = try await check.fetch(scope: .all)
    // The default Inbox is a synced list. Deleting its only snip must leave
    // that list intact. No other live metadata belongs in this test collection.
    let inbox = CloudRecordID.list(SnipList.inboxID, in: descriptor.metadataZone)
    guard fetched.zoneEvents.contains(.fetched(descriptor.metadataZone)),
          fetched.items.contains(where: {
            if case .record(let record) = $0 { return record.id == inbox }
            return false
          }),
          fetched.items.allSatisfy({ item in
            switch item {
            case .deleted: true
            case .record(let record): record.id == inbox && record.recordType == "List"
            case .failed: false
            }
          })
    else { throw Failure("Metadata deletion not confirmed") }
    print("Cloud Dev web contract confirmed deletion of snip, metadata and payload with Inbox retained")
  }

  @MainActor
  private func synchronize(_ library: LibraryAccount, stage: String) async throws {
    if library.settings.canEnable { await library.refresh() }
    let settled = await library.refresh()
    if case .failed(let issue) = library.settings.state {
      throw Failure("\(stage) failed (\(issue.diagnosticCode))")
    }
    guard settled, library.settings.mode == .iCloudSync, library.settings.state == .ready else {
      throw Failure("\(stage) did not settle")
    }
  }

  func cleanup(client: any CloudWebRequesting) async throws {
    // Construct every deletion from the locally generated UUID. A descriptor
    // returned by a server is never authority to delete an arbitrary zone.
    for zone in [descriptor.payloadZone, descriptor.metadataZone, control.zone] {
      let lookup = try CloudWebRecord.lookup(CloudRecordID(zone: zone, name: "probe"))
      try await CloudDevelopmentTransportContract.cleanupZone(delete: {
        try await CloudWebZone.modify(zone, create: false, client: client, account: account)
      }, zoneExists: {
        do {
          _ = try await client.request(.lookupRecords, body: lookup)
          return true
        } catch let error as CKError where error.code == .zoneNotFound { return false }
      })
    }
  }

  typealias Failure = CloudWebDevelopmentContract.Failure
}

@_spi(Maintainer)
public enum CloudWebDevelopmentContract {
  public struct Failure: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
  }

  /// Exercise Data Protection Keychain in a signed host without a live account.
  public static func checkKeychain() throws {
    let key = CloudWebKey(service: "SnipSnap.CloudDev.KeychainTest", id: UUID())
    let store = CloudWebKeychain()
    guard try store.read(key) == nil else { throw Failure("Keychain test key already exists") }
    try store.save(Data([1]), for: key, replacing: false)
    defer { try? store.remove(key) }
    guard try store.read(key) == Data([1]) else { throw Failure("Keychain insert failed") }
    try store.save(Data([2]), for: key, replacing: true)
    guard try store.read(key) == Data([2]) else { throw Failure("Keychain rotation failed") }
    try store.remove(key)
    guard try store.read(key) == nil else { throw Failure("Keychain removal failed") }
  }

  @MainActor
  public static func run(
    _ action: String, container: String, apiToken: String, signIn: LibraryAccounts.SignIn
  ) async throws {
    let store = CloudWebKeychain()
    let key = CloudWebKey(service: "SnipSnap.CloudDev.WebContract:" + container,
      id: UUID(uuidString: "c4f099c8-3d55-411b-b694-b31dc7483268")!)
    let saved = try store.read(key).map { try JSONDecoder().decode(CloudWebTestCollection.self, from: $0) }
    guard ["write", "verify", "cleanup"].contains(action), (action == "write") == (saved == nil) else {
      throw Failure(saved == nil ? "No saved session" : "Verify or clean up the existing test first")
    }
    let login = try CloudWebLogin(container: container, environment: "development", apiToken: apiToken)
    let native = CKContainer(identifier: container)
    let device = try await native.userRecordID()
    let collection: CloudWebTestCollection
    let session: CloudWebSession
    if action == "verify", let saved {
      collection = saved
      session = login.session(id: saved.id, account: saved.account)
      try await session.verify()
    } else {
      let credential = try await login.authenticate(token: signIn(login.signInURL()))
      guard credential.account != device.recordName,
            saved == nil || saved?.account == credential.account else {
        throw Failure("Sign in to the additional test account")
      }
      collection = saved ?? CloudWebTestCollection(id: UUID(), account: credential.account)
      session = login.session(id: collection.id, account: collection.account)
      if saved == nil { try store.save(JSONEncoder().encode(collection), for: key, replacing: false) }
      try await session.install(credential)
    }
    guard collection.account != device.recordName, try await native.userRecordID() == device else {
      throw Failure("Device account changed")
    }
    print("Cloud Dev web contract temporary zone prefix: \(collection.prefix)")
    var failure: Failure?
    if action != "cleanup" {
      do {
        try await collection.exercise(write: action == "write", client: session)
        if action == "write" { return } // Verify in a second signed test host.
      } catch {
        failure = error as? Failure ?? Failure("Library transfer failed")
      }
    }
    do {
      guard try await native.userRecordID() == device else { throw Failure("Device account changed") }
      try await session.verify()
      try await collection.cleanup(client: session)
      try await session.remove()
      try store.remove(key)
      guard try store.read(key) == nil else { throw Failure("Test marker retained") }
      print("Cloud Dev web contract confirmed zone and Keychain cleanup")
    } catch {
      throw Failure("\(failure.map { $0.description + ". " } ?? "")Cleanup incomplete for \(collection.prefix)")
    }
    if let failure { throw failure }
  }
}
#endif
