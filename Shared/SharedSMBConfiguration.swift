import Foundation
import MountainCore

/// Settings and state published to a single SMB File Provider domain.
enum SharedSMBConfiguration {
  static func stateDirectory(domainID: String) -> URL? {
    guard SMBConfiguration.isSMBDomain(domainID) else { return nil }
    return SharedConfiguration.containerURL?
      .appendingPathComponent("Mount/SMB", isDirectory: true)
      .appendingPathComponent(domainID, isDirectory: true)
  }

  static func load(domainID: String) -> SMBConfiguration? {
    guard let url = configurationURL(domainID: domainID),
      let data = try? Data(contentsOf: url),
      let configuration = try? JSONDecoder().decode(SMBConfiguration.self, from: data),
      configuration.domainID == domainID
    else { return nil }
    return configuration
  }

  static func save(_ configuration: SMBConfiguration) throws {
    guard let url = configurationURL(domainID: configuration.domainID) else {
      throw StorageError.noContainer
    }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(),
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(configuration).write(to: url, options: .atomic)
  }

  static func remove(domainID: String) throws {
    guard let url = configurationURL(domainID: domainID) else { return }
    do {
      try FileManager.default.removeItem(at: url)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      // The configuration was never published or has already been removed.
    }
  }

  private static func configurationURL(domainID: String) -> URL? {
    stateDirectory(domainID: domainID)?
      .appendingPathComponent("configuration.json", isDirectory: false)
  }

  private enum StorageError: LocalizedError {
    case noContainer

    var errorDescription: String? {
      "アプリの共有領域にアクセスできないため、SMB の設定を保存できません。"
    }
  }
}
