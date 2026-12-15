import Foundation

/// The device library retains its original paths. Additional libraries use opaque local IDs.
public struct ShareAccountRouting: Sendable {
  fileprivate enum Route: Codable, Equatable {
    case switching
    case device(revision: UUID)
    case additional(id: UUID, revision: UUID)

    var id: UUID? {
      guard case .additional(let id, _) = self else { return nil }
      return id
    }
  }

  /// Captured once when the extension opens. Returning to an account after
  /// disconnecting it must not revive an old share, even with the same ID.
  public struct Selection: Sendable {
    fileprivate let routing: ShareAccountRouting
    fileprivate let route: Route?

    public var id: UUID? { route?.id }
    public var sharedRootURL: URL { routing.root(for: id) }
    public var imports: ShareImportStore {
      ShareImportStore(sharedRootURL: sharedRootURL, selection: self)
    }

    func publish(_ commit: () throws -> Void) throws {
      try routing.coordinate {
        guard try routing.readRoute() == route else { throw ShareImportError.unavailableAccount }
        try commit()
      }
    }
  }

  private let sharedRootURL: URL

  public init(sharedRootURL: URL) {
    self.sharedRootURL = sharedRootURL
  }

  /// Invalidate open shares before changing the private index. If the app
  /// stops here, only the app can restore a destination from its saved index.
  package func beginSwitch(returningToDevice: Bool = false) throws {
    try coordinate {
      // A regular file here already prevents the extension from publishing.
      // It is safe to return to the device library, even if that file goes
      // away later. Other I/O errors may hide a still-usable destination.
      if returningToDevice,
         (try? FileManager.default.attributesOfItem(atPath: accountsURL.path)[.type] as? FileAttributeType) == .typeRegular {
        return
      }
      if try !directoryExists(accountsURL) { try DurableFile.createDirectory(accountsURL) }
      try DurableFile.write(JSONEncoder().encode(Route.switching), to: routeURL)
    }
  }

  public func select(_ id: UUID?) throws {
    if id == nil, try !directoryExists(accountsURL) { return }
    try coordinate {
      if try !directoryExists(accountsURL) {
        try DurableFile.createDirectory(accountsURL)
      }
      if let current = try? readRoute(), current.id == id { return }
      let route: Route
      if let id {
        if try !directoryExists(root(for: id)) {
          try DurableFile.createDirectory(root(for: id))
        }
        route = .additional(id: id, revision: UUID())
      } else {
        route = .device(revision: UUID())
      }
      try DurableFile.write(JSONEncoder().encode(route), to: routeURL)
    }
  }

  /// The app drains and publishes catalogs for each library independently.
  public func imports(for id: UUID?) -> ShareImportStore {
    ShareImportStore(sharedRootURL: root(for: id))
  }

  public func selected() throws -> Selection {
    Selection(routing: self, route: try readRoute())
  }

  // Serialize the final rename and selection changes across processes without
  // holding an App Group file lock (ADR 0031). Provider copies happen outside.
  private func coordinate(_ operation: () throws -> Void) throws {
    var error: NSError?
    var result: Result<Void, Error>?
    NSFileCoordinator().coordinate(writingItemAt: accountsURL, options: [], error: &error) { _ in
      result = Result { try operation() }
    }
    guard let result else { throw ShareImportError.unavailableAccount }
    try result.get()
  }

  private func readRoute() throws -> Route? {
    do {
      // Only an untouched device library has no routing directory. A missing file
      // inside an existing directory must never redirect a share to that library.
      guard try directoryExists(accountsURL) else { return nil }
      let attributes = try FileManager.default.attributesOfItem(atPath: routeURL.path)
      guard attributes[.type] as? FileAttributeType == .typeRegular else {
        throw ShareImportError.unavailableAccount
      }
      let route = try JSONDecoder().decode(Route.self, from: Data(contentsOf: routeURL))
      guard route != .switching else { throw ShareImportError.unavailableAccount }
      if let id = route.id, try !directoryExists(root(for: id)) {
        throw ShareImportError.unavailableAccount
      }
      return route
    } catch {
      throw ShareImportError.unavailableAccount
    }
  }

  private func directoryExists(_ url: URL) throws -> Bool {
    do {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      guard attributes[.type] as? FileAttributeType == .typeDirectory else {
        throw ShareImportError.unavailableAccount
      }
      return true
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
      return false
    }
  }

  private var accountsURL: URL {
    sharedRootURL.appendingPathComponent("ShareAccounts", isDirectory: true)
  }

  private var routeURL: URL {
    accountsURL.appendingPathComponent("selected.json", isDirectory: false)
  }

  private func root(for id: UUID?) -> URL {
    guard let id else { return sharedRootURL }
    return accountsURL.appendingPathComponent(id.uuidString, isDirectory: true)
  }
}
