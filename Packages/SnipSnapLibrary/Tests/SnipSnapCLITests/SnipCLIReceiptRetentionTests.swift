import Foundation
import SnipSnapCore
import SnipSnapPersistence
import Synchronization
import XCTest
@testable import SnipSnapCLI

/// Write receipts are kept for good, so no command may cost more as they accumulate.
final class SnipCLIReceiptRetentionTests: XCTestCase {
  private let testRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("snipsnap-cli-retention-tests-\(UUID().uuidString)")
  private lazy var root = testRoot

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: testRoot)
  }

  func testCommandReadsTheSameReceiptsHoweverManyAreRetained() async throws {
    var readsPerCommand: [Int] = []
    for retained in [0, 50] {
      root = testRoot.appendingPathComponent("\(retained)")
      let oldIDs = Set(try await retainWrites(retained).map(\.requestID))
      let appReads = ReceiptReads(), cliReads = ReceiptReads()
      let app = try await launchApp(readFile: { try appReads.read($0) })
      await app.waitForReceiptSweep()
      XCTAssertEqual(appReads.take().count, retained, "Launch checks each earlier receipt once")

      let cli = SnipCLIRequestStore(rootURL: root, readFile: { try cliReads.read($0) })
      let request = SnipCLIRequest(action: .listLists, scopeToken: "test")
      _ = try await cli.enqueue(request, readiness: try await cli.appReadiness())
      await app.processPending { SnipCLIReceipt(request: $0, status: .success) }
      guard case .completed = try await cli.state(for: request.requestID) else {
        return XCTFail("Expected the delivered read")
      }
      try await cli.releaseReceipt(request.requestID)
      _ = try await SnipCLIService.status(UUID(), store: cli)
      try await app.pruneAbandoned()

      let reads = appReads.take() + cliReads.take()
      XCTAssertTrue(oldIDs.isDisjoint(with: reads))
      readsPerCommand.append(reads.count)
    }
    XCTAssertEqual(readsPerCommand[0], readsPerCommand[1])
  }

  func testStalledLaunchSweepDoesNotBlockCommands() async throws {
    _ = try await retainWrites(1)
    let sweepStarted = expectation(description: "Sweep reached the old receipt")
    sweepStarted.assertForOverFulfill = false
    let resume = DispatchSemaphore(value: 0)
    let sweepEnded = Mutex(false)
    let app = try await launchApp(readFile: { url in
      if url.path.contains("/Receipts/") {
        sweepStarted.fulfill()
        _ = resume.wait(timeout: .now() + 10)
        sweepEnded.withLock { $0 = true }
      }
      return try Data(contentsOf: url)
    })
    await fulfillment(of: [sweepStarted], timeout: 10)

    let cli = SnipCLIRequestStore(rootURL: root)
    let request = SnipCLIRequest(action: .add(content: "New", list: nil, agentContext: nil),
                                 scopeToken: "test")
    _ = try await cli.enqueue(request, readiness: try await cli.appReadiness())
    await app.processPending { SnipCLIReceipt(request: $0, status: .success) }
    guard case .completed = try await cli.state(for: request.requestID) else {
      return XCTFail("Expected the command to finish")
    }
    XCTAssertFalse(sweepEnded.withLock { $0 }, "The command must finish during the sweep")
    resume.signal()
    await app.waitForReceiptSweep()
  }

  func testLaunchExpiresContentLeftByAnEarlierLaunch() async throws {
    let read = SnipCLIRequest(action: .showSnip(id: UUID()), scopeToken: "test")
    let rename = SnipCLIRequest(action: .createList(name: "Private list"), scopeToken: "test")
    let recentRead = SnipCLIRequest(action: .listLists, scopeToken: "test")
    try await deliver([read, rename, recentRead])
    try age(read)
    try age(rename)

    let clock = AdvancingClock()
    let app = try await launchApp(now: { clock.now })
    await app.waitForReceiptSweep()

    XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(read).path))
    XCTAssertFalse(try String(contentsOf: receiptURL(rename), encoding: .utf8).contains("Private"))
    XCTAssertTrue(FileManager.default.fileExists(atPath: receiptURL(recentRead).path))

    clock.advance(by: 2 * 60 * 60)
    try await app.pruneAbandoned()
    XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(recentRead).path))
    guard case .completed(let retry) = try await app.enqueue(rename) else {
      return XCTFail("An old write must keep its request ID")
    }
    XCTAssertTrue(retry.matches(rename))
  }

  func testRunningAppExpiresItsOwnReceipts() async throws {
    let clock = AdvancingClock()
    let app = try await launchApp(now: { clock.now })
    await app.waitForReceiptSweep()
    let read = SnipCLIRequest(action: .showSnip(id: UUID()), scopeToken: "test")
    let rename = SnipCLIRequest(action: .createList(name: "Private list"), scopeToken: "test")
    _ = try await app.enqueue(read)
    _ = try await app.enqueue(rename)
    await app.processPending { Self.privateReceipt($0) }
    try await app.pruneAbandoned()
    XCTAssertTrue(try String(contentsOf: receiptURL(read), encoding: .utf8).contains("Private"))
    XCTAssertTrue(try String(contentsOf: receiptURL(rename), encoding: .utf8).contains("Private"))

    clock.advance(by: 2 * 60 * 60)
    try await app.pruneAbandoned()
    XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(read).path))
    XCTAssertFalse(try String(contentsOf: receiptURL(rename), encoding: .utf8).contains("Private"))
  }

  func testRetryNeverReturnsContentPastItsWindow() async throws {
    let clock = AdvancingClock()
    let app = try await launchApp(now: { clock.now })
    await app.waitForReceiptSweep()
    let reads = (0..<2).map { _ in
      SnipCLIRequest(action: .showSnip(id: UUID()), scopeToken: "test")
    }
    let writes = (0..<2).map { _ in
      SnipCLIRequest(action: .createList(name: "Private list"), scopeToken: "test")
    }
    for request in reads + writes { _ = try await app.enqueue(request) }
    await app.processPending { Self.privateReceipt($0) }
    clock.advance(by: 2 * 60 * 60)

    // The app has not cleaned up yet, and the command leaves that to it.
    let cli = SnipCLIRequestStore(rootURL: root, now: { clock.now })
    let retriedRead = try await cli.enqueue(reads[0])
    let cancelledRead = try await cli.cancelPending(reads[1].requestID)
    XCTAssertEqual(retriedRead, .pending, "An expired read must run again")
    XCTAssertEqual(cancelledRead, .missing)
    for request in reads {
      XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(request).path))
    }
    for (request, state) in [
      (writes[0], try await cli.enqueue(writes[0])),
      (writes[1], try await cli.cancelPending(writes[1].requestID))
    ] {
      guard case .completed(let receipt) = state else {
        return XCTFail("An old write must keep its request ID")
      }
      XCTAssertTrue(receipt.matches(request))
      XCTAssertFalse(receipt.hasListWritePayload)
      XCTAssertFalse(try String(contentsOf: receiptURL(request), encoding: .utf8).contains("Private"))
    }
  }

  func testReceiptThatLandsInAFailedWriteStillExpires() async throws {
    let clock = AdvancingClock()
    let app = try await launchApp(now: { clock.now })
    await app.waitForReceiptSweep()
    let read = SnipCLIRequest(action: .showSnip(id: UUID()), scopeToken: "test")
    _ = try await app.enqueue(read)
    try FileManager.default.createDirectory(at: receiptsURL, withIntermediateDirectories: true)

    // Files can be added, but the folder can't be opened to sync it.
    try setPermissions(0o300, on: receiptsURL)
    await app.processPending { Self.privateReceipt($0) }
    try setPermissions(0o700, on: receiptsURL)
    XCTAssertTrue(try String(contentsOf: receiptURL(read), encoding: .utf8).contains("Private"))
    let marker = root.appendingPathComponent(
      "Agent/Commands/Processing/\(read.requestID.uuidString).json")
    XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "The write must have failed")

    clock.advance(by: 2 * 60 * 60)
    try await app.pruneAbandoned()
    XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(read).path))
  }

  func testTrackedReceiptSurvivesATemporaryLookupFailure() async throws {
    let clock = AdvancingClock()
    let app = try await launchApp(now: { clock.now })
    await app.waitForReceiptSweep()
    let read = SnipCLIRequest(action: .showSnip(id: UUID()), scopeToken: "test")
    _ = try await app.enqueue(read)
    await app.processPending { Self.privateReceipt($0) }
    clock.advance(by: 2 * 60 * 60)

    // The folder can be listed, but nothing in it can be looked up.
    try setPermissions(0o600, on: receiptsURL)
    try await app.pruneAbandoned()
    let retry = try? await app.enqueue(read)
    try setPermissions(0o700, on: receiptsURL)
    XCTAssertNil(retry, "A retry can't run while its earlier receipt can't be checked")
    XCTAssertTrue(FileManager.default.fileExists(atPath: receiptURL(read).path))

    try await app.pruneAbandoned()
    XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(read).path))
  }

  func testLaunchSweepRetriesAfterTheFolderCannotBeRead() async throws {
    let read = SnipCLIRequest(action: .showSnip(id: UUID()), scopeToken: "test")
    try await deliver([read])
    try age(read)
    let aside = root.appendingPathComponent("Receipts-aside")
    try FileManager.default.moveItem(at: receiptsURL, to: aside)
    try FileManager.default.createSymbolicLink(
      at: receiptsURL, withDestinationURL: root.appendingPathComponent("Unavailable"))
    let app = try await launchApp()
    await app.waitForReceiptSweep()
    try FileManager.default.removeItem(at: receiptsURL)
    try FileManager.default.moveItem(at: aside, to: receiptsURL)

    try await app.pruneAbandoned()
    await app.waitForReceiptSweep()
    XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(read).path))
  }

  func testLaunchSweepOpensOnlyRegularFiles() async throws {
    let read = SnipCLIRequest(action: .showSnip(id: UUID()), scopeToken: "test")
    try await deliver([read])
    try age(read)
    let outside = root.appendingPathComponent("outside.json")
    try FileManager.default.copyItem(at: receiptURL(read), to: outside)
    let folder = SnipCLIRequest(action: .listLists, scopeToken: "test")
    let link = SnipCLIRequest(action: .listLists, scopeToken: "test")
    try FileManager.default.createDirectory(
      at: receiptURL(folder), withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(
      at: receiptURL(link), withDestinationURL: outside)

    let reads = ReceiptReads()
    let app = try await launchApp(readFile: { try reads.read($0) })
    await app.waitForReceiptSweep()

    XCTAssertEqual(Set(reads.take()), [read.requestID])
    XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(read).path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
  }

  func testStatusExpiresReadsWhenNoAppIsRunning() async throws {
    let read = SnipCLIRequest(action: .showSnip(id: UUID()), scopeToken: "test")
    try await deliver([read])
    try age(read)
    let exited = SnipCLIAppInstance(pid: Int32.max, launchDate: Date(), applicationURL: root)
    try await SnipCLIRequestStore(rootURL: root).beginAppSession(exited)

    _ = try await SnipCLIService.status(UUID(), store: SnipCLIRequestStore(rootURL: root))

    XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL(read).path))
  }

  private func launchApp(
    now: @escaping @Sendable () -> Date = Date.init,
    readFile: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
  ) async throws -> SnipCLIRequestStore {
    let app = SnipCLIRequestStore(rootURL: root, now: now, readFile: readFile)
    try await app.beginAppSession(
      SnipCLIAppInstance(pid: getpid(), launchDate: Date(), applicationURL: root))
    try await app.pruneAbandoned()
    try await app.publishActiveScopeToken("test")
    return app
  }

  private func retainWrites(_ count: Int) async throws -> [SnipCLIRequest] {
    let requests = (0..<count).map { index in
      SnipCLIRequest(action: index.isMultiple(of: 2)
        ? .add(content: "Snip \(index)", list: nil, agentContext: nil)
        : .createList(name: "List \(index)"), scopeToken: "test")
    }
    try await deliver(requests)
    let earlier = SnipCLIRequestStore(rootURL: root)
    for request in requests {
      try await earlier.releaseReceipt(request.requestID)
      try age(request)
    }
    return requests
  }

  /// Leaves receipts as an earlier launch would.
  private func deliver(_ requests: [SnipCLIRequest]) async throws {
    let earlier = SnipCLIRequestStore(rootURL: root)
    try await earlier.publishActiveScopeToken("test")
    for request in requests { _ = try await earlier.enqueue(request) }
    await earlier.processPending { Self.privateReceipt($0) }
  }

  private static func privateReceipt(_ request: SnipCLIRequest) -> SnipCLIReceipt {
    SnipCLIReceipt(request: request, status: .success, lists: [
      SnipList(id: UUID(), name: "Private list", systemImage: "folder", position: 1)
    ])
  }

  private func age(_ request: SnipCLIRequest) throws {
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-2 * 60 * 60)],
      ofItemAtPath: receiptURL(request).path)
  }

  private func setPermissions(_ mode: Int, on url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
  }

  private var receiptsURL: URL { root.appendingPathComponent("Agent/Commands/Receipts") }

  private func receiptURL(_ request: SnipCLIRequest) -> URL {
    receiptsURL.appendingPathComponent("\(request.requestID.uuidString).json")
  }
}

private final class ReceiptReads: Sendable {
  private let ids = Mutex<[UUID]>([])

  func read(_ url: URL) throws -> Data {
    if url.deletingLastPathComponent().lastPathComponent == "Receipts",
      let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) {
      ids.withLock { $0.append(id) }
    }
    return try Data(contentsOf: url)
  }

  func take() -> [UUID] {
    ids.withLock { ids in
      defer { ids = [] }
      return ids
    }
  }
}

private final class AdvancingClock: Sendable {
  private let offset = Mutex<TimeInterval>(0)

  var now: Date { Date().addingTimeInterval(offset.withLock { $0 }) }

  func advance(by interval: TimeInterval) {
    offset.withLock { $0 += interval }
  }
}
