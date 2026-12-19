import Foundation
import MountainCore
import Security

/// Secrets in the Keychain group the host app shares with the File Provider extension.
enum SharedCredentials {
  static let service = "run.kan.s3mountain.r2"
  private static let smbService = "run.kan.s3mountain.smb"

  struct Failure: Error, Equatable {
    let status: OSStatus
  }

  static func secret(accountID: String, accessKeyID: String) throws -> String? {
    try read(identity(service: service, account: "\(accountID):\(accessKeyID)"))
  }

  static func save(_ secret: String, accountID: String, accessKeyID: String) throws {
    try write(secret, matching: identity(service: service, account: "\(accountID):\(accessKeyID)"))
  }

  static func delete(accountID: String, accessKeyID: String) throws {
    try remove(identity(service: service, account: "\(accountID):\(accessKeyID)"))
  }

  static func smbPassword(domainID: String) throws -> String? {
    try read(smbIdentity(domainID: domainID))
  }

  static func saveSMBPassword(_ password: String, domainID: String) throws {
    try write(password, matching: smbIdentity(domainID: domainID))
  }

  static func deleteSMBPassword(domainID: String) throws {
    try remove(smbIdentity(domainID: domainID))
  }

  private static func read(_ identity: [String: Any]) throws -> String? {
    var query = identity
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = item as? Data,
      let value = String(data: data, encoding: .utf8)
    else { throw Failure(status: status) }
    return value
  }

  private static func write(_ secret: String, matching query: [String: Any]) throws {
    let attributes: [String: Any] = [
      kSecValueData as String: Data(secret.utf8),
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
    ]
    var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw Failure(status: status) }
  }

  private static func remove(_ query: [String: Any]) throws {
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw Failure(status: status)
    }
  }

  private static func smbIdentity(domainID: String) throws -> [String: Any] {
    guard SMBConfiguration.isSMBDomain(domainID) else { throw Failure(status: errSecParam) }
    return identity(service: smbService, account: domainID)
  }

  private static func identity(service: String, account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrAccessGroup as String: SharedConfiguration.keychainGroup,
      kSecUseDataProtectionKeychain as String: true,
    ]
  }
}
