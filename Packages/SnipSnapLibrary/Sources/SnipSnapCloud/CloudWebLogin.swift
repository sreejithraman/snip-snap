import CloudKit
import Foundation
import SnipSnapCore

struct CloudWebCredential: Sendable, CustomStringConvertible {
  let account: String
  fileprivate let token: String
  fileprivate let service: String

  var description: String { "CloudWebCredential" }
}

struct CloudWebLogin: Sendable {
  private let service: String
  private let base: String
  private let apiToken: String?
  fileprivate let network: any CloudWebNetworking
  fileprivate let store: any CloudWebStoring

  // Keep the Keychain namespace usable when a build lacks its web client ID.
  // Such a build can still finish signing out, but cannot make a web request.
  var canConnect: Bool { apiToken != nil }

  init(container: String, environment: String, apiToken: String?) throws {
    try self.init(container: container, environment: environment, apiToken: apiToken,
      bundleID: Bundle.main.bundleIdentifier, network: CloudWebURLSession())
  }

  init(container: String, environment: String, apiToken: String?, bundleID: String?,
       network: any CloudWebNetworking, store: any CloudWebStoring = CloudWebKeychain()) throws {
    let environment = environment.lowercased()
    guard container.range(of: #"\AiCloud(?:\.[a-zA-Z0-9-]+)+\z"#, options: .regularExpression) != nil,
          ["development", "production"].contains(environment), let bundleID, !bundleID.isEmpty,
          apiToken?.isEmpty != true, apiToken?.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    else { throw CKError(.invalidArguments) }
    base = "https://api.apple-cloudkit.com/database/1/\(container)/\(environment)/"
    service = "\(bundleID):SnipSnap.CloudWeb:\(container):\(environment)"
    self.apiToken = apiToken?.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
    self.network = network
    self.store = store
  }

  func signInURL() async throws -> URL {
    let reply = try await call()
    let status = reply.response.statusCode
    guard (200..<300).contains(status) || (400..<500).contains(status),
          let fields = reply.fields, fields.serverErrorCode == "AUTHENTICATION_REQUIRED"
    else { throw reply.failure ?? CKError(.serverRejectedRequest) }
    guard let address = fields.redirectURL, let url = URL(string: address), Self.appleURL(url)
    else { throw CKError(.serverRejectedRequest) }
    return url
  }

  static func appleURL(_ url: URL, asset: Bool = false) -> Bool {
    guard url.scheme == "https", url.user == nil, url.password == nil,
          url.port == nil || url.port == 443, let host = url.host(percentEncoded: true)?.lowercased(),
          host.range(of: #"\A[a-z0-9-]+(?:\.[a-z0-9-]+)*\z"#, options: .regularExpression) != nil else { return false }
    if asset && host.hasSuffix(".icloud-content.com") { return true }
    return ["apple.com", "icloud.com", "apple-cloudkit.com"].contains {
      host == $0 || host.hasSuffix("." + $0)
    }
  }

  func authenticate(token: String) async throws -> CloudWebCredential {
    guard !token.isEmpty else { throw CKError(.notAuthenticated) }
    let reply = try await call(token: token)
    if let failure = reply.failure { throw failure }
    guard let account = reply.fields?.caller,
          !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw CKError(.notAuthenticated) }
    return CloudWebCredential(account: account, token: reply.rotation ?? token, service: service)
  }

  func session(id: UUID, account: String) -> CloudWebSession {
    CloudWebSession(login: self, key: CloudWebKey(service: service, id: id), account: account)
  }

  fileprivate func call(
    token: String? = nil, endpoint: CloudWebEndpoint? = nil, body: Data? = nil
  ) async throws -> CloudWebReply {
    guard let apiToken else { throw CKError(.invalidArguments) }
    let path = endpoint.map { "private/" + $0.rawValue } ?? "public/users/caller"
    var address = base + path + "?ckAPIToken=" + apiToken
    if let token {
      guard let escaped = token.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
      else { throw CKError(.notAuthenticated) }
      address += "&ckWebAuthToken=" + escaped
    }
    guard let url = URL(string: address) else { throw CKError(.invalidArguments) }
    var request = URLRequest(url: url)
    if let body {
      request.httpMethod = "POST"
      request.httpBody = body
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    return try await network.reply(to: request)
  }
}

/// One instance per library. The lease covers the entire exchange, including
/// persistence of a rotated token before any following request can start.
actor CloudWebSession: CloudWebRequesting {
  private struct Saved: Codable {
    let account: String
    let token: String
    let revision: UUID
  }

  // Cache the verified revision only. Each operation must still be able to
  // read the credential while the device is unlocked.
  private enum Authorization: Equatable {
    case unchecked, verified(UUID), blocked, removing, removed
  }

  private let gate = AsyncOperationGate()
  private let login: CloudWebLogin
  private let key: CloudWebKey
  private let account: String
  private var authorization = Authorization.unchecked

  nonisolated var canConnect: Bool { login.canConnect }

  fileprivate init(login: CloudWebLogin, key: CloudWebKey, account: String) {
    self.login = login
    self.key = key
    self.account = account
  }

  private func requireActive() throws {
    guard authorization != .removing && authorization != .removed else { throw CKError(.notAuthenticated) }
  }

  func remove() async throws {
    // Retire first, even if cancellation or a locked Keychain delays deletion.
    guard authorization != .removed else { return }
    authorization = .removing
    try await gate.withLease { try await self.removeSerially() }
  }

  private func removeSerially() throws {
    guard authorization != .removed else { return }
    if try hasOwnedEntry() {
      try withStore { try login.store.remove(key) }
    }
    authorization = .removed
  }

  // The local UUID owns this slot. A damaged value cannot authenticate, but
  // the verified owner can replace or remove it. Preserve a different owner.
  private func hasOwnedEntry() throws -> Bool {
    struct Owner: Decodable { let account: String }
    return try withStore {
      guard let data = try login.store.read(key) else { return false }
      if let owner = try? JSONDecoder().decode(Owner.self, from: data), owner.account != account {
        throw CKError(.notAuthenticated)
      }
      return true
    }
  }

  private func withStore<Value>(_ operation: () throws -> Value) throws -> Value {
    do { return try operation() }
    catch let error as CKError where error.code == .accountTemporarilyUnavailable {
      throw CKError(.accountTemporarilyUnavailable)
    } catch { throw CKError(.notAuthenticated) }
  }

  func install(_ credential: CloudWebCredential) async throws {
    try await gate.withLease { try await self.installSerially(credential) }
  }

  private func installSerially(_ credential: CloudWebCredential) throws {
    try requireActive()
    guard canConnect else { throw CKError(.invalidArguments) }
    authorization = .blocked
    guard credential.account == account, credential.service == key.service else { throw CKError(.notAuthenticated) }
    try persist(credential.token, replacing: hasOwnedEntry())
  }

  private func read() throws -> Saved? {
    try withStore {
      guard let data = try login.store.read(key) else { return nil }
      let saved = try JSONDecoder().decode(Saved.self, from: data)
      guard saved.account == account, !saved.token.isEmpty else { throw CKError(.notAuthenticated) }
      return saved
    }
  }

  private func persist(_ token: String, replacing: Bool) throws {
    let saved = Saved(account: account, token: token, revision: UUID())
    authorization = .blocked
    do {
      try withStore { try login.store.save(JSONEncoder().encode(saved), for: key, replacing: replacing) }
      authorization = .verified(saved.revision)
    } catch let error as CKError where error.code == .accountTemporarilyUnavailable {
      // Revalidate the durable credential with Apple after unlock. Never
      // keep a token in memory as a substitute for an inaccessible Keychain.
      authorization = .unchecked
      throw error
    }
  }

  func verify() async throws {
    try await gate.withLease { _ = try await self.authorizedToken(forceCheck: true) }
  }

  private func authorizedToken(forceCheck: Bool = false) async throws -> String {
    try requireActive()
    guard authorization != .blocked, let saved = try read() else { throw CKError(.notAuthenticated) }
    if !forceCheck && authorization == .verified(saved.revision) { return saved.token }
    authorization = .unchecked
    let credential: CloudWebCredential
    do {
      credential = try await login.authenticate(token: saved.token)
      guard credential.account == account else { throw CKError(.notAuthenticated) }
    } catch let error as CKError where error.code == .notAuthenticated {
      try requireActive()
      authorization = .blocked
      throw error
    }
    try requireActive()
    if credential.token != saved.token {
      try persist(credential.token, replacing: true)
    } else {
      authorization = .verified(saved.revision)
    }
    return credential.token
  }

  func request(_ endpoint: CloudWebEndpoint, body: Data) async throws -> Data {
    try await gate.withLease { try await self.send(endpoint, body: body) }
  }

  private func send(_ endpoint: CloudWebEndpoint, body: Data) async throws -> Data {
    let token = try await authorizedToken()
    let reply = try await login.call(token: token, endpoint: endpoint, body: body)
    try requireActive()
    let failure = reply.failure
    if failure?.code == .notAuthenticated {
      authorization = .blocked
      throw CKError(.notAuthenticated)
    }
    if let rotation = reply.rotation, rotation != token {
      try persist(rotation, replacing: true)
    }
    if let failure { throw failure }
    return reply.data
  }

  func upload(file: URL, to url: URL) async throws -> Data {
    guard CloudWebLogin.appleURL(url, asset: true) else { throw CKError(.serverRejectedRequest) }
    guard file.isFileURL else { throw CKError(.assetFileNotFound) }
    return try await gate.withLease {
      _ = try await self.authorizedToken()
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
      let reply = try await self.login.network.reply(to: request, file: file)
      try await self.requireActive()
      if let failure = reply.failure { throw failure }
      return reply.data
    }
  }

  func download(from url: URL) async throws -> URL {
    guard CloudWebLogin.appleURL(url, asset: true) else { throw CKError(.serverRejectedRequest) }
    return try await gate.withLease {
      _ = try await self.authorizedToken()
      let file = try await self.login.network.downloadFile(from: url)
      do {
        try await self.requireActive()
        try Task.checkCancellation()
        return file
      } catch {
        try? FileManager.default.removeItem(at: file)
        throw error
      }
    }
  }
}
