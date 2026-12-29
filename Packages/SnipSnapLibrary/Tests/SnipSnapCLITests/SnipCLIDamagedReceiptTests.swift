import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest
@testable import SnipSnapCLI

/// Receipts that can't be read, belong to another request, or were never shown.
final class SnipCLIDamagedReceiptTests: XCTestCase {
  private var root: URL!
  private var store: SnipCLIRequestStore!

  override func setUp() async throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    store = SnipCLIRequestStore(rootURL: root)
    try await store.publishActiveScopeToken("test")
  }

  override func tearDown() {
    for folder in ["Receipts", "Processing"] { try? setPermissions(0o700, on: folder) }
    try? FileManager.default.removeItem(at: root)
  }

  // MARK: Running twice

  func testRetryStopsWhileReceiptsCannotBeReached() async throws {
    let request = try await finish(.createList(name: "Once"))
    try setPermissions(0o600, on: "Receipts")
    do {
      let state = try await store.enqueue(request)
      XCTFail("An unreachable receipt must not read as missing, got \(state).")
    } catch {}
    try setPermissions(0o700, on: "Receipts")
    await assertNothingRuns()
  }

  func testQueuedRequestDoesNotRunOnceItHasAReceipt() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Once"), scopeToken: "test")
    _ = try await store.enqueue(request)
    let receipt = SnipCLIReceipt(request: request, status: .success)
    try write(receipt, for: request.requestID)
    await assertNothingRuns()
    let state = try await store.state(for: request.requestID)
    XCTAssertEqual(state, .completed(receipt))
    XCTAssertFalse(FileManager.default.fileExists(atPath: url("Pending", request.requestID).path))
  }

  func testQueuedRequestDoesNotRunWhileReceiptsCannotBeReached() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Once"), scopeToken: "test")
    _ = try await store.enqueue(request)
    try write(SnipCLIReceipt(request: request, status: .success), for: request.requestID)
    try setPermissions(0o600, on: "Receipts")
    await assertNothingRuns()
  }

  func testRetryStopsWhileTheReceiptsFolderIsABrokenLink() async throws {
    let request = try await finish(.createList(name: "Once"))
    try replaceReceiptsWithBrokenLink()
    do {
      let state = try await store.enqueue(request)
      XCTFail("An unreachable receipt must not read as missing, got \(state).")
    } catch {}
    await assertNothingRuns()
  }

  func testQueuedRequestDoesNotRunWhileTheReceiptsFolderIsABrokenLink() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Once"), scopeToken: "test")
    _ = try await store.enqueue(request)
    try write(SnipCLIReceipt(request: request, status: .success), for: request.requestID)
    try replaceReceiptsWithBrokenLink()
    await assertNothingRuns()
  }

  func testUnreachableProcessingMarkerDoesNotReadAsMissing() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Once"), scopeToken: "test")
    _ = try await store.enqueue(request)
    await store.processPending { _ in throw SnipCLIOutcomeUncertain() }
    try setPermissions(0o600, on: "Processing")
    do {
      let state = try await store.state(for: request.requestID)
      XCTFail("An unreachable marker must not read as missing, got \(state).")
    } catch {}
  }

  // MARK: Another request's receipt

  func testStatusRefusesAnotherRequestsReceipt() async throws {
    let other = SnipCLIRequest(action: .createList(name: "Other"), scopeToken: "test")
    let id = UUID()
    try write(SnipCLIReceipt(request: other, status: .success), for: id)
    do {
      let state = try await SnipCLIService.status(id, store: store)
      XCTFail("Status must answer only for the requested ID, got \(state).")
    } catch is DecodingError {}
    XCTAssertTrue(FileManager.default.fileExists(atPath: url("Receipts", id).path))
  }

  func testStatusRefusesAnotherRequestsQueuedCommand() async throws {
    let other = SnipCLIRequest(action: .createList(name: "Other"), scopeToken: "test")
    _ = try await store.enqueue(other)
    try await assertStatusRefuses(movingRecordOf: other, in: "Pending")
  }

  func testStatusRefusesAnotherRequestsStartedCommand() async throws {
    let other = SnipCLIRequest(action: .createList(name: "Other"), scopeToken: "test")
    _ = try await store.enqueue(other)
    await store.processPending { _ in throw SnipCLIOutcomeUncertain() }
    try await assertStatusRefuses(movingRecordOf: other, in: "Processing")
  }

  func testRequestDoesNotRunBesideAnotherRequestsReceipt() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Once"), scopeToken: "test")
    let other = SnipCLIRequest(action: request.action, scopeToken: "test")
    try write(SnipCLIReceipt(request: other, status: .success), for: request.requestID)
    do {
      _ = try await store.enqueue(request)
      XCTFail("A damaged receipt must stop the request.")
    } catch is DecodingError {}
    await assertNothingRuns()
  }

  func testCleanupKeepsAnotherRequestsReceipt() async throws {
    let other = SnipCLIRequest(action: .listLists, scopeToken: "test")
    let id = UUID()
    try write(SnipCLIReceipt(request: other, status: .success), for: id)
    try age(url("Receipts", id))
    try await store.pruneAbandoned()
    XCTAssertTrue(FileManager.default.fileExists(atPath: url("Receipts", id).path))
  }

  func testLinkedReceiptIsRefused() async throws {
    let request = try await finish(.listLists)
    let receipt = url("Receipts", request.requestID)
    let outside = root.appendingPathComponent("outside.json")
    try FileManager.default.moveItem(at: receipt, to: outside)
    try FileManager.default.createSymbolicLink(at: receipt, withDestinationURL: outside)
    try age(outside)
    do {
      let state = try await SnipCLIService.status(request.requestID, store: store)
      XCTFail("A linked receipt never expires, so it must be refused, got \(state).")
    } catch is DecodingError {}
    XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
  }

  // MARK: Results that were never shown

  func testStatusKeepsAResultItCouldNotPrint() async throws {
    let request = try await finish(.listLists)
    try runCLI(["status", request.requestID.uuidString], closing: \.standardOutput)
    try await assertKept(request)
  }

  func testCommandKeepsAResultItCouldNotPrint() async throws {
    let request = try await finish(.listLists)
    try runCLI(["lists", "--request-id", request.requestID.uuidString], closing: \.standardOutput)
    try await assertKept(request)
  }

  func testStatusKeepsAFailureItCouldNotPrint() async throws {
    let request = try await finish(.extended(.data(.exportBackup(path: "/Secret.zip"))), status: .failed)
    try runCLI(["status", request.requestID.uuidString], closing: \.standardError)
    try await assertKept(request)
  }

  func testCommandKeepsAFailureItCouldNotPrint() async throws {
    let request = try await finish(.extended(.data(.exportBackup(path: "/Secret.zip"))), status: .failed)
    try runCLI(["backup", "export", "/Secret.zip", "--request-id", request.requestID.uuidString],
               closing: \.standardError)
    try await assertKept(request)
  }

  func testStatusClearsAResultItPrinted() async throws {
    let request = try await finish(.listLists)
    try runCLI(["status", request.requestID.uuidString], closing: nil)
    let state = try await store.state(for: request.requestID)
    XCTAssertEqual(state, .missing)
  }

  // MARK: Helpers

  private static let message = "Cannot write /Secret.zip."

  private func finish(
    _ action: SnipCLIAction, status: SnipCLIReceipt.Status = .success
  ) async throws -> SnipCLIRequest {
    let request = SnipCLIRequest(action: action, scopeToken: "test")
    _ = try await store.enqueue(request)
    await store.processPending {
      SnipCLIReceipt(request: $0, status: status, lists: [
        SnipList(id: UUID(), name: "Private", systemImage: "folder", position: 1)
      ], message: Self.message)
    }
    return request
  }

  private func assertStatusRefuses(
    movingRecordOf other: SnipCLIRequest, in folder: String
  ) async throws {
    let id = UUID()
    try FileManager.default.moveItem(at: url(folder, other.requestID), to: url(folder, id))
    do {
      let state = try await SnipCLIService.status(id, store: store)
      XCTFail("Status must answer only for the requested ID, got \(state).")
    } catch is DecodingError {}
  }

  /// The folder's real contents move aside, as if its disk were gone.
  private func replaceReceiptsWithBrokenLink() throws {
    let receipts = root.appendingPathComponent("Agent/Commands/Receipts")
    try FileManager.default.moveItem(at: receipts, to: root.appendingPathComponent("Receipts-aside"))
    try FileManager.default.createSymbolicLink(
      at: receipts, withDestinationURL: root.appendingPathComponent("Unavailable"))
  }

  private func assertNothingRuns() async {
    await store.processPending { received in
      XCTFail("The request must not run.")
      return SnipCLIReceipt(request: received, status: .success)
    }
  }

  private func assertKept(_ request: SnipCLIRequest) async throws {
    guard case .completed(let receipt) = try await store.state(for: request.requestID) else {
      return XCTFail("A result nobody saw must stay for the next status check.")
    }
    XCTAssertEqual(receipt.message, Self.message)
    XCTAssertEqual(receipt.lists.map(\.name), ["Private"])
  }

  /// Runs the tool with one output already closed at the reading end.
  private func runCLI(_ arguments: [String], closing closed: KeyPath<Process, Any?>?) throws {
    let process = Process()
    process.executableURL = Bundle(for: Self.self).bundleURL
      .deletingLastPathComponent().appendingPathComponent("snipsnap")
    process.arguments = arguments
    var environment = ProcessInfo.processInfo.environment
    environment.removeValue(forKey: "SNIP_SNAP_APP_PATH")
    environment["SNIP_SNAP_CLI_NO_LAUNCH"] = "1"
    environment["SNIP_SNAP_STORE_PATH"] = root.appendingPathComponent("items.json").path
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    try pipe.fileHandleForReading.close()
    process.standardOutput = closed == \.standardOutput ? pipe : FileHandle.nullDevice
    process.standardError = closed == \.standardError ? pipe : FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
  }

  private func write(_ receipt: SnipCLIReceipt, for id: UUID) throws {
    let file = url("Receipts", id)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(receipt).write(to: file, options: .atomic)
  }

  private func age(_ file: URL) throws {
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-2 * 60 * 60)], ofItemAtPath: file.path)
  }

  private func setPermissions(_ mode: Int, on folder: String) throws {
    try FileManager.default.setAttributes([.posixPermissions: mode],
      ofItemAtPath: root.appendingPathComponent("Agent/Commands/\(folder)").path)
  }

  private func url(_ folder: String, _ id: UUID) -> URL {
    root.appendingPathComponent("Agent/Commands/\(folder)/\(id.uuidString).json")
  }
}
