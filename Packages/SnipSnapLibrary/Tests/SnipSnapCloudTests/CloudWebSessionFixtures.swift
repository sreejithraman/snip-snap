import CloudKit
import Foundation
import Synchronization
import XCTest
@testable import SnipSnapCloud

actor WebNetwork: CloudWebNetworking {
  struct Call {
    let request: URLRequest
    let file: URL?
  }
  private(set) var calls: [Call] = []
  private var replies: [(Int, String, [String: String])] = []
  private var stall: CloudKitCallStall?

  func stallNextRequest(_ stall: CloudKitCallStall) { self.stall = stall }

  func reply(_ status: Int = 200, _ json: String, headers: [String: String] = [:]) {
    replies.append((status, json, headers))
  }

  func send(_ request: URLRequest, file: URL?) async throws -> (Data, URLResponse) {
    calls.append(Call(request: request, file: file))
    guard !replies.isEmpty else {
      throw URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLErrorKey: request.url!])
    }
    let (status, json, headers) = replies.removeFirst()
    await Task.yield()
    if let stall {
      self.stall = nil
      await stall.enter()
    }
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
    return (Data(json.utf8), response)
  }

  private(set) var downloads: [URL] = []

  func download(_ request: URLRequest) async throws -> (URL, URLResponse) {
    let (data, response) = try await send(request, file: nil)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try data.write(to: file)
    downloads.append(file)
    return (file, response)
  }
}

func expectWebError(
  _ code: CKError.Code, file: StaticString = #filePath, line: UInt = #line,
  _ operation: () async throws -> Void
) async {
  do {
    try await operation()
    XCTFail("Unexpected success", file: file, line: line)
  } catch let error as CKError {
    XCTAssertEqual(error.code, code, file: file, line: line)
    XCTAssertNil((error as NSError).userInfo[NSUnderlyingErrorKey], file: file, line: line)
  } catch {
    XCTFail("Unsanitized failure", file: file, line: line)
  }
}

extension WebNetwork.Call {
  var token: String? {
    guard let url = request.url else { return nil }
    return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
      .first(where: { $0.name == "ckWebAuthToken" })?.value
  }
}

func webLogin(_ network: WebNetwork, _ store: WebStore, container: String = "iCloud.example",
              environment: String = "Development", bundleID: String = "app") throws -> CloudWebLogin {
  try CloudWebLogin(container: container, environment: environment, apiToken: "test",
    bundleID: bundleID, network: network, store: store)
}

final class WebStore: CloudWebStoring {
  private let data = Mutex<[CloudWebKey: Data]>([:])
  let failWrites = Mutex(false)
  let locked = Mutex(false)
  var count: Int { data.withLock { $0.count } }

  func corruptValues() {
    data.withLock { values in values = values.mapValues { _ in Data([0]) } }
  }

  func read(_ key: CloudWebKey) throws -> Data? {
    if locked.withLock({ $0 }) { throw CKError(.accountTemporarilyUnavailable) }
    return data.withLock { $0[key] }
  }

  func save(_ value: Data, for key: CloudWebKey, replacing: Bool) throws {
    if locked.withLock({ $0 }) { throw CKError(.accountTemporarilyUnavailable) }
    if failWrites.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) }
    try data.withLock {
      guard ($0[key] != nil) == replacing else { throw CocoaError(.fileWriteUnknown) }
      $0[key] = value
    }
  }

  func remove(_ key: CloudWebKey) throws {
    if failWrites.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) }
    data.withLock { $0[key] = nil }
  }
}

func installedSession(_ network: WebNetwork, _ store: WebStore, id: UUID = UUID()) async throws -> CloudWebSession {
  let login = try webLogin(network, store)
  await network.reply(200, #"{"users":[{"userRecordName":"additional"}]}"#)
  let credential = try await login.authenticate(token: "t0")
  let session = login.session(id: id, account: credential.account)
  try await session.install(credential)
  return session
}
