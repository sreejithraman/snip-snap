import Foundation
import SnipSnapPersistence

/// A local UUID owns all of a library's paths. Names are for display only.
/// Removing the name hides the library until the same CloudKit user signs in again.
struct LibraryAccountIndex: Codable {
  struct Entry: Codable, Equatable, Identifiable {
    let id: UUID
    let account: String
    var name: String?
    var removingCredential = false
  }

  var entries: [Entry] = []
  var selectedID: UUID?

  static func load(at url: URL) throws -> Self {
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch CocoaError.fileReadNoSuchFile {
      return Self()
    }
    let index = try JSONDecoder().decode(Self.self, from: data)
    guard Set(index.entries.map(\.id)).count == index.entries.count,
          Set(index.entries.map(\.account)).count == index.entries.count,
          index.entries.allSatisfy({ !$0.account.isEmpty && !($0.removingCredential && $0.name != nil) }),
          index.selectedID == nil || index.entries.contains(where: { $0.id == index.selectedID && $0.name != nil })
    else { throw LibraryAccountIssue.unavailable }
    for entry in index.entries {
      if let name = entry.name {
        guard try index.validatedName(name, excluding: entry.id) == name else {
          throw LibraryAccountIssue.unavailable
        }
      }
    }
    return index
  }

  func save(at url: URL) throws {
    try DurableFile.write(JSONEncoder().encode(self), to: url)
  }

  mutating func markForRemoval(_ id: UUID, hasCredential: Bool = true) throws {
    guard let row = entries.firstIndex(where: { $0.id == id }) else { throw LibraryAccountIssue.unavailable }
    entries[row].name = nil
    entries[row].removingCredential = hasCredential
    if selectedID == id { selectedID = nil }
  }

  func validatedName(_ input: String, excluding id: UUID? = nil) throws -> String {
    let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (1...60).contains(name.count), name.rangeOfCharacter(from: .controlCharacters) == nil,
          name.rangeOfCharacter(from: .newlines) == nil else { throw LibraryAccountIssue.invalidName }
    guard !entries.contains(where: {
      $0.id != id && $0.name?.caseInsensitiveCompare(name) == .orderedSame
    }) else { throw LibraryAccountIssue.nameInUse }
    return name
  }

  mutating func connect(name: String, account: String, device: ICloudAccountState) throws -> Entry {
    switch device {
    case .available(let current):
      guard account != current else { throw LibraryAccountIssue.deviceAccount }
    case .noAccount: break
    case .restricted, .temporarilyUnavailable, .couldNotDetermine:
      throw LibraryAccountIssue.checkDevice
    }
    guard !account.isEmpty else { throw LibraryAccountIssue.signInFailed }
    if let i = entries.firstIndex(where: { $0.account == account }) {
      guard entries[i].name == nil else { throw LibraryAccountIssue.alreadyAdded }
      guard !entries[i].removingCredential else { throw LibraryAccountIssue.unavailable }
      entries[i].name = name
      return entries[i]
    }
    let entry = Entry(id: UUID(), account: account, name: name)
    entries.append(entry)
    return entry
  }
}

public enum LibraryAccountIssue: Error, Equatable {
  case invalidName, nameInUse, alreadyAdded, deviceAccount, checkDevice
  case wrongAccount, signInFailed, unavailable, finishEditing, signOutFailed
}
