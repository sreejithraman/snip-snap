import Foundation
import SnipSnapCore
import Synchronization
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

final class CloudLibraryReadCountTests: XCTestCase {
  func testReadingAttachmentStatesReadsNoLibrary() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudLibraryReadCountTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    let descriptor = CloudCollectionDescriptor.fresh(ownerName: "owner")
    try await persistence.seedEmptyActiveStore(
      namespace: descriptor.namespace(cloudScope: "private", accountLineage: "account").binding)
    let handler = SnipSnapCloudAttachmentHandler(
      persistence: { persistence },
      controlTransport: FakeCloudControlTransport(server: FakeCloudServer()),
      accountStateSource: nil,
      makeAttachmentCoordinator: { _, _, _ in fatalError("Reading states must not start a transfer") },
      ownerName: "owner")
    let reads = Mutex(0)

    let states = try await SnipStoreUse.$observer.withValue({ use in
      if use == .fullRead { reads.withLock { $0 += 1 } }
    }) { try await handler.syncedAttachmentStates() }

    XCTAssertTrue(states.isEmpty)
    XCTAssertEqual(reads.withLock { $0 }, 0)
  }
}
