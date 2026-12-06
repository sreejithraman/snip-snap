import CloudKit
import Foundation
import XCTest
@testable import SnipSnapCore
@testable import SnipSnapCloud

final class SnipDoneDateCloudTests: XCTestCase {
  func testEncryptedDoneTimeRoundTripsAndClears() throws {
    let zone = CloudZoneID(name: "metadata", ownerName: "owner")
    var snip = Snip(content: "Task", origin: .quickEntry, isDone: true, doneAt: Date(timeIntervalSince1970: 123))
    let record = try CloudKitRecordMapper.record(for: CloudFullRecordCodec.snipDraft(snip, in: zone))
    XCTAssertNil(record["doneAt"], "The Done time is an encrypted field")
    let typed = try CloudFullRecordCodec.snip(from: CloudKitRecordMapper.snapshot(record))
    XCTAssertEqual(typed.doneAt, snip.doneAt)
    snip.isDone = false
    let cleared = try CloudKitRecordMapper.record(for: CloudFullRecordCodec.snipDraft(snip, accepted: typed))
    XCTAssertNil(try CloudFullRecordCodec.snip(from: CloudKitRecordMapper.snapshot(cleared)).doneAt)
  }

  func testConcurrentDoneOnTwoDevicesMergesWithoutConflict() throws {
    let snip = Snip(content: "Task", origin: .quickEntry)
    let base = CloudSnipMergeFields(id: snip.id, requestID: snip.requestID, createdAt: snip.createdAt, originRaw: snip.origin.rawValue, text: snip.content, source: nil, isDone: false, placement: CloudSnipPlacement(listID: snip.listID, orderKey: snip.manualSortKey), updatedAt: snip.updatedAt)
    var local = base
    local.isDone = true
    local.doneAt = Date(timeIntervalSince1970: 100)
    var server = base
    server.isDone = true
    server.doneAt = Date(timeIntervalSince1970: 200)
    let result = try CloudThreeWayMerge.snip(base: base, local: local, server: server)
    XCTAssertNil(result.conflict)
    XCTAssertTrue(result.merged.isDone)
    XCTAssertEqual(result.merged.doneAt, server.doneAt)
  }

  func testNotDoneOnOneDeviceDropsTheOtherDevicesDoneTime() throws {
    let snip = Snip(content: "Task", origin: .quickEntry)
    var base = CloudSnipMergeFields(id: snip.id, requestID: snip.requestID, createdAt: snip.createdAt, originRaw: snip.origin.rawValue, text: snip.content, source: nil, isDone: true, placement: CloudSnipPlacement(listID: snip.listID, orderKey: snip.manualSortKey), updatedAt: snip.updatedAt)
    base.doneAt = Date(timeIntervalSince1970: 100)
    var local = base
    local.isDone = false
    local.doneAt = nil
    var server = base
    server.text = "Edited elsewhere"
    let merged = try CloudThreeWayMerge.snip(base: base, local: local, server: server).merged
    XCTAssertFalse(merged.isDone)
    XCTAssertNil(merged.doneAt)
  }
}
