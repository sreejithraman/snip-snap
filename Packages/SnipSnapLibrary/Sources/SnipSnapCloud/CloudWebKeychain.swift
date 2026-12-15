import CloudKit
import Foundation
import Security
import SnipSnapCore

struct CloudWebKey: Hashable, Sendable {
  let service: String
  let id: UUID
}

protocol CloudWebStoring: Sendable {
  func read(_ key: CloudWebKey) throws -> Data?
  func save(_ value: Data, for key: CloudWebKey, replacing: Bool) throws
  func remove(_ key: CloudWebKey) throws
}

struct CloudWebKeychain: CloudWebStoring {
  private func check(_ status: OSStatus, operation: StaticString) throws {
    guard status != errSecSuccess else { return }
    AppDiagnosticRecorder.live.record(.failure(
      operation: operation, errorCode: "keychain.\(status)", visibility: .background
    ))
    if status == errSecInteractionNotAllowed || status == errSecNotAvailable {
      throw CKError(.accountTemporarilyUnavailable)
    }
    throw CKError(.notAuthenticated)
  }

  private func query(_ key: CloudWebKey) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: key.service,
      kSecAttrAccount as String: key.id.uuidString,
      kSecUseDataProtectionKeychain as String: true,
      kSecAttrSynchronizable as String: false,
    ]
  }

  func read(_ key: CloudWebKey) throws -> Data? {
    var query = query(key)
    query[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    try check(status, operation: "account.keychain_read")
    guard let value = result as? Data else { throw CKError(.notAuthenticated) }
    return value
  }

  func save(_ value: Data, for key: CloudWebKey, replacing: Bool) throws {
    let attributes: [String: Any] = [
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
      kSecValueData as String: value,
    ]
    let status: OSStatus
    if replacing {
      status = SecItemUpdate(query(key) as CFDictionary, attributes as CFDictionary)
    } else {
      let item = query(key).merging(attributes) { _, new in new }
      status = SecItemAdd(item as CFDictionary, nil)
    }
    try check(status, operation: "account.keychain_save")
  }

  func remove(_ key: CloudWebKey) throws {
    let status = SecItemDelete(query(key) as CFDictionary)
    if status != errSecItemNotFound { try check(status, operation: "account.keychain_remove") }
  }
}
