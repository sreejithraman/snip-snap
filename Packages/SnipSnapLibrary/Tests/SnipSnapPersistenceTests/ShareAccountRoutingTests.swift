import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

final class ShareAccountRoutingTests: XCTestCase {
  func testLegacyDeviceShareUsesExistingCatalogAndInboxWithoutCreatingARoute() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let routing = ShareAccountRouting(sharedRootURL: root)
    try routing.select(nil)
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

    let legacy = ShareImportStore(sharedRootURL: root)
    let work = SnipList(id: UUID(), name: "Work", systemImage: "list.bullet", position: 1)
    try await legacy.publishAvailableLists([.inbox, work])
    let selection = try routing.selected()
    XCTAssertNil(selection.id)
    let lists = await selection.imports.availableLists()
    XCTAssertEqual(lists, [.inbox, work])
    _ = try await selection.imports.save(ShareImportRequest(content: "Device", destinationListID: work.id))
    let count = await legacy.pendingImportCount()
    XCTAssertEqual(count, 1)
  }

  func testSelectedCatalogAndAttachmentQueueStayWithTheirLibraryAcrossSwitches() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let routing = ShareAccountRouting(sharedRootURL: root)
    let first = UUID(), second = UUID()
    let work = SnipList(id: UUID(), name: "Work", systemImage: "list.bullet", position: 1)
    try routing.select(first)
    try await routing.imports(for: first).publishAvailableLists([.inbox, work])
    let selection = try ShareAccountRouting(sharedRootURL: root).selected()
    XCTAssertEqual(selection.id, first)
    let staging = try ShareImportStagingArea(sharedRootURL: selection.sharedRootURL)
    let file = root.appendingPathComponent("note.txt")
    let bytes = Data("Private attachment".utf8)
    try bytes.write(to: file)
    let attachment = try staging.copyProviderFile(at: file)
    try FileManager.default.removeItem(at: file)
    _ = try await selection.imports.save(ShareImportRequest(
      content: "Private share", destinationListID: work.id,
      attachments: [attachment], requestID: staging.requestID
    ))

    for other in [second, nil] {
      try routing.select(other)
      let active = try routing.selected()
      XCTAssertEqual(active.id, other)
      XCTAssertNotEqual(active.sharedRootURL, selection.sharedRootURL)
      let lists = await active.imports.availableLists()
      let count = await routing.imports(for: other).pendingImportCount()
      XCTAssertEqual(lists, [.inbox])
      XCTAssertEqual(count, 0)
    }
    try routing.select(first)
    let lists = try await routing.selected().imports.availableLists()
    let count = await routing.imports(for: first).pendingImportCount()
    XCTAssertEqual(lists, [.inbox, work])
    XCTAssertEqual(count, 1)
    let pending = selection.sharedRootURL
      .appendingPathComponent("Share/PendingImports/\(staging.requestID.uuidString).ready")
    XCTAssertEqual(try Data(contentsOf: pending.appendingPathComponent(attachment.relativePath)), bytes)
  }

  func testMissingOrCorruptSelectionNeverFallsBackToDevice() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let routing = ShareAccountRouting(sharedRootURL: root)
    try routing.select(UUID())
    let route = root.appendingPathComponent("ShareAccounts/selected.json")
    try Data("{}".utf8).write(to: route)
    XCTAssertThrowsError(try routing.selected())
    try FileManager.default.removeItem(at: route)
    XCTAssertThrowsError(try routing.selected())
    try routing.select(nil)
    XCTAssertNil(try routing.selected().id)
  }

  func testUnavailableOrRedirectedAccountDirectoryBlocksShare() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let routing = ShareAccountRouting(sharedRootURL: root)
    try routing.select(UUID())
    let account = try routing.selected().sharedRootURL
    try FileManager.default.removeItem(at: account)
    XCTAssertThrowsError(try routing.selected())
    try FileManager.default.createSymbolicLink(at: account, withDestinationURL: root)
    XCTAssertThrowsError(try routing.selected())
  }

  func testOpenShareCannotRecreateAnUnavailableAccountAtSave() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let routing = ShareAccountRouting(sharedRootURL: root)
    try routing.select(UUID())
    let selection = try routing.selected()
    try FileManager.default.removeItem(at: selection.sharedRootURL)
    do {
      _ = try await selection.imports.save(ShareImportRequest(
        content: "Unavailable account", destinationListID: SnipList.inboxID
      ))
      XCTFail("Saving to an unavailable account should fail")
    } catch {
      XCTAssertEqual(error as? ShareImportError, .unavailableAccount)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: selection.sharedRootURL.path))
  }

  func testOpenShareCannotPublishAfterSwitchEvenWhenOriginalAccountReturns() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let routing = ShareAccountRouting(sharedRootURL: root)
    let device = try routing.selected()
    let id = UUID()
    try routing.select(id)
    let additional = try routing.selected()
    try routing.select(nil)
    try routing.select(id)
    for selection in [device, additional] {
      do {
        _ = try await selection.imports.save(ShareImportRequest(
          content: "Stale share", destinationListID: SnipList.inboxID
        ))
        XCTFail("A share opened before switching must require a fresh selection")
      } catch {
        XCTAssertEqual(error as? ShareImportError, .unavailableAccount)
      }
      let count = await routing.imports(for: selection.id).pendingImportCount()
      XCTAssertEqual(count, 0)
    }

    let current = try routing.selected()
    try routing.select(id)
    _ = try await current.imports.save(ShareImportRequest(
      content: "Current share", destinationListID: SnipList.inboxID
    ))
    let count = await routing.imports(for: id).pendingImportCount()
    XCTAssertEqual(count, 1)
  }

  func testInterruptedSwitchMakesShareUnavailableUntilTheCommittedSelectionIsRestored() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let routing = ShareAccountRouting(sharedRootURL: root)
    let first = UUID()
    let second = UUID()
    try routing.select(first)
    for committedID in [first, second, nil] {
      try routing.beginSwitch()
      let extensionRoute = ShareAccountRouting(sharedRootURL: root)
      XCTAssertThrowsError(try extensionRoute.selected()) {
        XCTAssertEqual($0 as? ShareImportError, .unavailableAccount)
      }
      try routing.select(committedID)
      XCTAssertEqual(try extensionRoute.selected().id, committedID)
    }
  }

  private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  }
}
