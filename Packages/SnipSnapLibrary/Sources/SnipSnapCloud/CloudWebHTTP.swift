import CloudKit
import Foundation

protocol CloudWebNetworking: Sendable {
  func send(_ request: URLRequest, file: URL?) async throws -> (Data, URLResponse)
  func download(_ request: URLRequest) async throws -> (URL, URLResponse)
}

final class CloudWebURLSession: CloudWebNetworking {
  private let session: URLSession

  init() {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
  }

  deinit { session.invalidateAndCancel() }

  func send(_ request: URLRequest, file: URL?) async throws -> (Data, URLResponse) {
    if let file { return try await session.upload(for: request, fromFile: file) }
    return try await session.data(for: request)
  }

  func download(_ request: URLRequest) async throws -> (URL, URLResponse) {
    try await session.download(for: request)
  }

  private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
      completionHandler(nil)
    }
  }
}

struct CloudWebReply {
  struct Fields: Decodable {
    let serverErrorCode: String?
    let redirectURL: String?
    struct Identity: Decodable { let userRecordName: String? }
    let userRecordName: String?
    let users: [Identity]?
    let retryAfter: Double?

    // users/caller returns the identity directly or inside a single-user envelope.
    var caller: String? {
      guard let users else { return userRecordName }
      guard userRecordName == nil, users.count == 1 else { return nil }
      return users.first?.userRecordName
    }
  }

  let data: Data
  let response: HTTPURLResponse
  let fields: Fields?

  var rotation: String? {
    for header in ["X-Apple-CloudKit-Web-Auth-Token", "X-Apple-CloudKit-Session"] {
      if let value = response.value(forHTTPHeaderField: header), !value.isEmpty { return value }
    }
    return nil
  }

  var failure: CKError? {
    let status = response.statusCode
    if (200..<300).contains(status), let fields, fields.serverErrorCode == nil { return nil }
    if status == 401 || status == 421 { return CKError(.notAuthenticated) }
    let header = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
    return CloudWebFailure.error(fields?.serverErrorCode, status: status, retryAfter: fields?.retryAfter ?? header)
  }
}

extension CloudWebNetworking {
  func reply(to request: URLRequest, file: URL? = nil) async throws -> CloudWebReply {
    let (data, response) = try await sanitized { try await send(request, file: file) }
    guard let http = response as? HTTPURLResponse, !(300..<400).contains(http.statusCode)
    else { throw CKError(.serverRejectedRequest) }
    let fields = try? JSONDecoder().decode(CloudWebReply.Fields.self, from: data)
    return CloudWebReply(data: data, response: http, fields: fields)
  }

  func downloadFile(from url: URL) async throws -> URL {
    let (file, response) = try await sanitized { try await download(URLRequest(url: url)) }
    let status = (response as? HTTPURLResponse)?.statusCode
    guard status == 200 else {
      try? FileManager.default.removeItem(at: file)
      throw CloudWebFailure.error(nil, status: status ?? 0)
    }
    return file
  }

  // URL errors can include the full query, including account tokens or signed asset URLs.
  private func sanitized<Value>(_ operation: () async throws -> Value) async throws -> Value {
    do { return try await operation() }
    catch is CancellationError { throw CancellationError() }
    catch let error as URLError where error.code == .cancelled { throw CancellationError() }
    catch let error as URLError where error.code == .notConnectedToInternet { throw CKError(.networkUnavailable) }
    catch { throw CKError(.networkFailure) }
  }
}
