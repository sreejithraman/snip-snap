import CloudKit
import Foundation
import Observation
import SnipSnapCore
import SnipSnapPersistence

/// The original device library has no extra entry, no new store and no token.
/// The private index commits the selection. Share is suspended across the commit.
@MainActor @Observable
public final class LibraryAccounts {
  public typealias SignIn = @MainActor (URL) async throws -> String

  public private(set) var accounts: [LibraryAccount] = []
  public struct UnavailableAccount: Identifiable {
    public let id: UUID
    public let name: String
  }
  public var unavailableAccounts: [UnavailableAccount] {
    let open = Set(accounts.map(\.id))
    return index.entries.compactMap { entry in
      guard let name = entry.name, !open.contains(entry.id) else { return nil }
      return UnavailableAccount(id: entry.id, name: name)
    }
  }
  public private(set) var shareUnavailable = false
  public private(set) var selected: LibraryAccount?
  public var selectedID: UUID? { selected?.id }
  public private(set) var isBusy = false
  public var issue: LibraryAccountIssue?
  public var canAdd: Bool { available && (configuration?.login?.canConnect == true || isFixture) }
  public var callbackPath: String { configuration?.callbackPath ?? "" }
  @ObservationIgnored public var canSwitch: @MainActor () -> Bool = { true }
  @ObservationIgnored public var canSignOut: @MainActor (UUID) -> Bool = { _ in true }
  @ObservationIgnored public var didSelect: @MainActor (LibraryAccount?) -> Void = { _ in }
  @ObservationIgnored public var didSignOut: @MainActor (UUID) -> Void = { _ in }

  private let root: URL
  private let cacheRoot: URL?
  private let routing: ShareAccountRouting?
  private let configuration: CloudWebConfiguration?
  private var index = LibraryAccountIndex()
  private var available = false
  @ObservationIgnored private var polling: Task<Void, Never>?
  @ObservationIgnored private var inForeground = false
  private var indexURL: URL { root.appendingPathComponent("libraries.json") }
  private var isFixture: Bool {
    #if DEBUG
    configuration?.scope == CloudWebConfiguration.fixture.scope
    #else
    false
    #endif
  }

  public convenience init(libraryRootURL: URL, attachmentCacheRootURL: URL?, shareRootURL: URL? = nil) {
    self.init(
      root: libraryRootURL.appendingPathComponent("Accounts", isDirectory: true),
      cacheRoot: attachmentCacheRootURL, shareRoot: shareRootURL, configuration: .live()
    )
  }

  #if DEBUG
  public convenience init(testRootURL: URL, shareRootURL: URL? = nil) {
    self.init(root: testRootURL, cacheRoot: nil, shareRoot: shareRootURL, configuration: .fixture)
  }
  #endif

  init(root: URL, cacheRoot: URL?, shareRoot: URL?, configuration: CloudWebConfiguration?) {
    self.configuration = configuration
    self.root = root.appendingPathComponent(configuration?.scope ?? "Unconfigured", isDirectory: true)
    self.cacheRoot = cacheRoot
    routing = shareRoot.map(ShareAccountRouting.init(sharedRootURL:))
    guard configuration != nil else {
      publishRoute()
      return
    }
    do {
      index = try LibraryAccountIndex.load(at: indexURL)
      // A damaged store must not prevent access to the other libraries. Keep
      // its identity in the index, so no other account can claim the directory.
      for entry in index.entries where entry.name != nil {
        do { accounts.append(try open(entry)) }
        catch { issue = .unavailable }
      }
      selected = accounts.first { $0.id == index.selectedID }
      available = true
      publishRoute()
    } catch {
      // A damaged index can't authorize a share, even to the device account.
      try? routing?.beginSwitch()
      issue = .unavailable
    }
  }

  private func publishRoute() {
    do {
      try routing?.select(selectedID)
      shareUnavailable = false
    } catch {
      AppDiagnosticRecorder.live.record(.failure(operation: "account.share", error: error, visibility: .background))
      shareUnavailable = true
    }
  }

  private func open(_ entry: LibraryAccountIndex.Entry) throws -> LibraryAccount {
    let directory = root.appendingPathComponent(entry.id.uuidString, isDirectory: true)
    if FileManager.default.fileExists(atPath: directory.path) {
      let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
      guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw LibraryAccountIssue.unavailable }
    }
    return try LibraryAccount(
      entry: entry, rootURL: directory,
      cacheRootURL: cacheRoot?.appendingPathComponent(entry.id.uuidString, isDirectory: true),
      shareImports: routing?.imports(for: entry.id),
      client: configuration?.login?.session(id: entry.id, account: entry.account)
    )
  }

  public func select(_ id: UUID?) {
    guard !isBusy, available, id != selectedID else { return }
    let account = accounts.first { $0.id == id }
    guard account?.id == id else { return }
    issue = nil
    do {
      try activate(account, in: index)
    } catch {
      issue = error as? LibraryAccountIssue ?? .unavailable
    }
  }

  private func activate(_ account: LibraryAccount?, in proposed: LibraryAccountIndex) throws {
    guard canSwitch() else { throw LibraryAccountIssue.finishEditing }
    var updated = proposed
    updated.selectedID = account?.id
    do {
      try routing?.beginSwitch()
      try persist(updated)
    } catch {
      // A file write can fail after its rename. Only the original index
      // authorizes restoring the old route. Otherwise wait for relaunch.
      if available { publishRoute() }
      throw error
    }
    if let account, !accounts.contains(where: { $0.id == account.id }) {
      accounts.append(account)
    }
    selected = account
    publishRoute()
    didSelect(account)
    startPolling()
  }

  private func persist(_ updated: LibraryAccountIndex) throws {
    guard available else { throw LibraryAccountIssue.unavailable }
    do {
      try updated.save(at: indexURL)
      index = updated
    } catch {
      AppDiagnosticRecorder.live.record(.failure(operation: "account.save", error: error, visibility: .user))
      available = (try? LibraryAccountIndex.load(at: indexURL)) == index
      throw error
    }
  }

  public func rename(_ id: UUID, to input: String) {
    guard !isBusy, available, let row = index.entries.firstIndex(where: { $0.id == id }),
          let account = accounts.first(where: { $0.id == id }) else { return }
    issue = nil
    do {
      let name = try index.validatedName(input, excluding: id)
      var updated = index
      updated.entries[row].name = name
      try persist(updated)
      account.name = name
    } catch {
      issue = error as? LibraryAccountIssue ?? .unavailable
    }
  }

  public func add(name input: String, signIn: @escaping SignIn) async {
    guard canAdd, !isBusy else { return }
    issue = nil
    isBusy = true
    defer { isBusy = false }
    do {
      guard canSwitch() else { throw LibraryAccountIssue.finishEditing }
      if index.entries.contains(where: \.removingCredential) {
        await removePendingCredentials()
        guard issue == nil else { return }
      }
      let name = try index.validatedName(input)
      let credential: CloudWebCredential?
      let recordName: String
      let device: ICloudAccountState
      if let login = configuration?.login, let source = configuration?.device {
        let verified = try await authenticate(login, signIn: signIn)
        credential = verified
        recordName = verified.account
        device = await source.currentAccountState()
      } else {
        #if DEBUG
        guard isFixture else { throw LibraryAccountIssue.unavailable }
        credential = nil
        recordName = "fixture-" + name.lowercased()
        device = .noAccount
        #else
        throw LibraryAccountIssue.unavailable
        #endif
      }
      try Task.checkCancellation()
      var updated = index
      let entry = try updated.connect(name: name, account: recordName, device: device)
      let account = try open(entry)
      // An interrupted sign-in follows the same recovery path as an interrupted
      // sign-out. Never leave a Keychain entry without a durable owner.
      if credential != nil {
        var pending = updated
        try pending.markForRemoval(entry.id)
        try persist(pending)
      }
      do {
        if let credential {
          guard let client = account.client else { throw LibraryAccountIssue.unavailable }
          try await install(credential, in: client)
        }
        try Task.checkCancellation()
        try activate(account, in: updated)
      } catch {
        // Cancelling an editor must not cancel removal of its unused credential.
        if let client = account.client {
          do { try await Task { try await finishRemoval(entry.id, client: client) }.value }
          catch {
            AppDiagnosticRecorder.live.record(.failure(operation: "account.sign_out", error: error, visibility: .background))
          }
        }
        throw error
      }
    } catch is CancellationError {
      return
    } catch {
      if !(error is LibraryAccountIssue) {
        AppDiagnosticRecorder.live.record(.failure(operation: "account.open", error: error, visibility: .user))
      }
      issue = error as? LibraryAccountIssue ?? .unavailable
    }
  }

  private func authenticate(_ login: CloudWebLogin, signIn: SignIn) async throws -> CloudWebCredential {
    do {
      let token = try await signIn(login.signInURL())
      try Task.checkCancellation()
      return try await login.authenticate(token: token)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw LibraryAccountIssue.signInFailed
    }
  }

  private func install(_ credential: CloudWebCredential, in client: CloudWebSession) async throws {
    do { try await client.install(credential) }
    catch is CancellationError { throw CancellationError() }
    catch {
      AppDiagnosticRecorder.live.record(.failure(operation: "account.sign_in", error: error, visibility: .user))
      throw LibraryAccountIssue.credentialUnavailable
    }
  }

  public func reconnect(_ id: UUID, signIn: @escaping SignIn) async {
    guard !isBusy, canAdd, let login = configuration?.login,
          let account = accounts.first(where: { $0.id == id }), let client = account.client,
          let entry = index.entries.first(where: { $0.id == id }) else { return }
    issue = nil
    isBusy = true
    defer { isBusy = false }
    do {
      let credential = try await authenticate(login, signIn: signIn)
      try Task.checkCancellation()
      guard credential.account == entry.account else { throw LibraryAccountIssue.wrongAccount }
      try await install(credential, in: client)
      await account.retry()
    } catch is CancellationError {
      return
    } catch {
      issue = error as? LibraryAccountIssue ?? .signInFailed
    }
  }

  public func signOut(_ id: UUID) async {
    guard !isBusy, available,
          let entry = index.entries.first(where: { $0.id == id && $0.name != nil }) else { return }
    let account = accounts.first { $0.id == id }
    let client = account?.client ?? configuration?.login?.session(id: id, account: entry.account)
    guard client != nil || isFixture else { issue = .signOutFailed; return }
    guard canSignOut(id) else { issue = .finishEditing; return }
    issue = nil
    isBusy = true
    defer { isBusy = false }
    do {
      var updated = index
      try updated.markForRemoval(id, hasCredential: client != nil)
      if selectedID == id { try activate(nil, in: updated) }
      else { try persist(updated) }
      account?.disconnect()
      accounts.removeAll { $0.id == id }
      didSignOut(id)
      await account?.waitForDisconnect()
      if let client { try await finishRemoval(id, client: client) }
    } catch {
      issue = error as? LibraryAccountIssue ?? .signOutFailed
    }
  }

  private func finishRemoval(_ id: UUID, client: CloudWebSession) async throws {
    try await client.remove()
    var updated = index
    guard let row = updated.entries.firstIndex(where: { $0.id == id && $0.removingCredential })
    else { throw LibraryAccountIssue.unavailable }
    updated.entries[row].removingCredential = false
    try persist(updated)
  }

  private func finishSignOut() async {
    guard !isBusy else { return }
    isBusy = true
    defer { isBusy = false }
    await removePendingCredentials()
  }

  private func removePendingCredentials() async {
    guard let login = configuration?.login else { return }
    if issue == .signOutFailed { issue = nil }
    for entry in index.entries where entry.removingCredential {
      do {
        try await finishRemoval(entry.id, client: login.session(id: entry.id, account: entry.account))
      } catch {
        issue = .signOutFailed
      }
    }
  }

  public func foreground() {
    guard available, !inForeground else { return }
    inForeground = true
    if shareUnavailable { publishRoute() }
    if index.entries.contains(where: \.removingCredential) {
      Task { await finishSignOut() }
    }
    startPolling()
  }

  public func background() {
    inForeground = false
    polling?.cancel()
    polling = nil
  }

  private func startPolling() {
    polling?.cancel()
    guard inForeground, let selected, selected.client?.canConnect == true else { return }
    polling = Task { [weak selected] in
      while !Task.isCancelled, let selected {
        // Leaving the foreground stops the timer. Keep the in-flight operation
        // bound to the library that started it so its result is still applied.
        _ = await Task { await selected.refresh() }.value
        let delay = switch selected.settings.state {
        case .failed, .enabling: 90
        default: 30
        }
        try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(4))
      }
    }
  }
}
