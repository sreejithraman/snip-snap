import CloudKit
import Foundation
import XCTest
@testable import SnipSnapCloud

final class CloudWebHTTPTests: XCTestCase {
  func testSignedAssetsUseSeparateFileRequestsAndNeverReceiveAccountTokens() async throws {
    let network = WebNetwork()
    let session: any CloudWebRequesting = try await installedSession(network, WebStore())
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let upload = try XCTUnwrap(URL(string: "https://assets.icloud.com/upload?signature=signed"))
    let download = try XCTUnwrap(URL(string: "https://a.icloud-content.com/path?signature=download"))
    await network.reply(200, #"{"singleFile":{"size":3}}"#, headers: ["X-Apple-CloudKit-Session": "ignore"])
    let receipt = try await session.upload(file: file, to: upload)
    XCTAssertEqual(receipt, Data(#"{"singleFile":{"size":3}}"#.utf8))

    await network.reply(200, "abc")
    let temporary = try await session.download(from: download)
    defer { try? FileManager.default.removeItem(at: temporary) }
    XCTAssertEqual(try Data(contentsOf: temporary), Data("abc".utf8))
    await network.reply(200, "{}")
    _ = try await session.request(.lookupRecords, body: Data())
    let calls = await network.calls
    XCTAssertEqual(calls.count, 4)
    let assets = calls.dropFirst().prefix(2)
    XCTAssertEqual(assets.map(\.request.url), [upload, download])
    XCTAssertEqual(assets.map(\.request.httpMethod), ["POST", "GET"])
    XCTAssertEqual(assets.map(\.file), [file, nil])
    XCTAssertTrue(assets.allSatisfy { $0.request.httpBody == nil && $0.request.value(forHTTPHeaderField: "Authorization") == nil })
    XCTAssertEqual(assets.first?.request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
    XCTAssertEqual(calls.last?.token, "t0")
  }

  func testRefusesUntrustedAssetsAndCleansUpRedirectAndErrorBodies() async throws {
    let network = WebNetwork()
    let session = try await installedSession(network, WebStore())
    for address in ["http://apple.com", "https://fakeicloud.com", "https://a.icloud-content.com.example.org",
                    "https://name:password@icloud.com", "https://apple.com:8080"] {
      let url = try XCTUnwrap(URL(string: address))
      await expectWebError(.serverRejectedRequest) { _ = try await session.download(from: url) }
      await expectWebError(.serverRejectedRequest) {
        _ = try await session.upload(file: URL(fileURLWithPath: "/tmp/unused"), to: url)
      }
    }
    let signed = try XCTUnwrap(URL(string: "https://assets.icloud.com/download?signature=private"))
    await network.reply(302, "redirect")
    await expectWebError(.serverRejectedRequest) { _ = try await session.download(from: signed) }
    await network.reply(403, "permission")
    await expectWebError(.permissionFailure) { _ = try await session.download(from: signed) }
    let downloads = await network.downloads
    XCTAssertEqual(downloads.count, 2)
    XCTAssertTrue(downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    let calls = await network.calls
    XCTAssertEqual(calls.count, 3)
  }

  func testRetryDelaySurvivesSanitizationButServerAndURLErrorDetailsDoNot() async throws {
    let network = WebNetwork()
    let session = try await installedSession(network, WebStore())
    await network.reply(429, #"{"serverErrorCode":"THROTTLED","reason":"private-detail","retryAfter":14}"#)
    await network.reply(503, "private-detail", headers: ["Retry-After": "14"])
    await network.reply(503, #"{"serverErrorCode":"ZONE_BUSY","retryAfter":14}"#)
    await network.reply(503, #"{"serverErrorCode":"ZONE_BUSY"}"#, headers: ["Retry-After": "14"])
    XCTAssertThrowsError(try CloudWebZone.checkError(["serverErrorCode": "ZONE_BUSY", "retryAfter": 14.0])) {
      XCTAssertEqual(($0 as? CKError)?.retryAfterSeconds, 14)
    }
    for code: CKError.Code in [.requestRateLimited, .serviceUnavailable, .zoneBusy, .zoneBusy] {
      do {
        _ = try await session.request(.changes, body: Data())
        XCTFail("Ignored server backoff")
      } catch let error as CKError {
        XCTAssertEqual(error.code, code)
        XCTAssertEqual(error.retryAfterSeconds, 14)
        XCTAssertFalse(String(reflecting: error).contains("private-detail"))
      }
    }
    let signed = try XCTUnwrap(URL(string: "https://assets.icloud.com/file?signature=private-detail"))
    do {
      _ = try await session.download(from: signed)
      XCTFail("Expected the simulated connection failure")
    } catch let error as CKError {
      XCTAssertEqual(error.code, .networkUnavailable)
      XCTAssertFalse(String(reflecting: (error as NSError).userInfo).contains("private-detail"))
    }
    await network.reply(421, "no body")
    await expectWebError(.notAuthenticated) { try await session.verify() }
  }
}
