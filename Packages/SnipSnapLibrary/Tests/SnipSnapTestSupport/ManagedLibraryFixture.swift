import Foundation
import SnipSnapCore
import SnipSnapPersistence

/// A library that sync mode owns, holding one snip and one list, whose store tests can damage.
public struct ManagedLibraryFixture: Sendable {
  public static let snip = "Kept"
  public static let list = "Trip"

  public let modeRootURL: URL
  public let storeURL: URL
  private let storeID: UUID

  /// With `synced` false, the library is one that iCloud sync was turned off for.
  public init(modeRootURL: URL, synced: Bool = false) async throws {
    let persistence = try SwiftDataSyncModePersistence(rootURL: modeRootURL)
    if synced {
      let namespace = ICloudSyncNamespaceBinding(
        scope: "private", accountLineage: "account", generation: UUID(),
        zones: [
          ICloudSyncZoneBinding(name: "data", ownerName: "owner"),
          ICloudSyncZoneBinding(name: "payload", ownerName: "owner"),
        ])
      try await persistence.seedEmptyActiveStore(namespace: namespace)
    }
    let library = try await persistence.activeLibrary()
    _ = try await library.perform(
      .createList(name: Self.list, systemImage: "airplane"), sortedBy: .manual)
    _ = try await library.perform(
      .add(
        content: Self.snip, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
        attachmentURLs: [], requestID: UUID(), now: Date()),
      sortedBy: .manual)
    self.modeRootURL = modeRootURL
    storeID = try await persistence.snapshot().activeStore.id
    storeURL = try LegacySyncModeFixture.storeDirectory(storeID: storeID, inSyncModeRoot: modeRootURL)
      .appendingPathComponent("snips.store")
  }

  /// The library can't be read until `repair()`.
  public func damage() throws {
    try StoreSQL.duplicateFirstRow(of: "ZSTOREDSNIPRECORD", on: storeURL)
  }

  public func repair() throws {
    try StoreSQL.removeLastRow(of: "ZSTOREDSNIPRECORD", on: storeURL)
  }

  /// Makes a synced library one from before full-record sync. Sync mode then reads the store as it
  /// starts, so a damaged store stops all of sync mode instead of one read.
  public func requireUpgrade() throws {
    try LegacySyncModeFixture.storeDirectory(storeID: storeID, inSyncModeRoot: modeRootURL) {
      $0["syncProtocol"] = "legacyTextV1"
    }
  }

  /// Leaves an unfinished mode change, which sync mode clears as it starts, and makes saving that
  /// fail until `allowActivationSave()`.
  public func blockActivationSave() async throws {
    let persistence = try SwiftDataSyncModePersistence(rootURL: modeRootURL)
    let namespace = try await persistence.snapshot().activeStore.namespace
    _ = try await persistence.beginTransition(
      to: namespace == nil ? .iCloudSync : .localOnly,
      namespace: namespace == nil
        ? ICloudSyncNamespaceBinding(
          scope: "private", accountLineage: "account", generation: UUID(),
          zones: [ICloudSyncZoneBinding(name: "data", ownerName: "owner")])
        : nil)
    try setModeRootPermissions(0o500)
  }

  public func allowActivationSave() throws {
    try setModeRootPermissions(0o700)
  }

  private func setModeRootPermissions(_ permissions: Int) throws {
    try FileManager.default.setAttributes(
      [.posixPermissions: permissions], ofItemAtPath: modeRootURL.path)
  }
}
