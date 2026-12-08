import CryptoKit
import Foundation

public struct SMBConfiguration: Codable, Equatable, Sendable {
  private static let domainPrefix = "smb."

  public let address: URL
  public let host: String
  public let port: Int
  public let share: String
  public let rootPath: String
  public let username: String
  public let workgroup: String
  public let guest: Bool

  public init(_ text: String, username: String, workgroup: String = "", guest: Bool = false) throws
  {
    let address = try NetworkShareAddress(text, using: .smb).address
    guard let host = address.host(percentEncoded: false) else { throw SMBError.shareRequired }
    let components = address.path(percentEncoded: false).split(separator: "/").map(String.init)
    guard let share = components.first else { throw SMBError.shareRequired }
    for component in components { try Self.checkName(component) }
    let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
    guard guest || !username.isEmpty else { throw SMBError.credentialsRequired }

    self.address = address
    self.host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    port = address.port ?? 445
    self.share = share
    rootPath = components.dropFirst().joined(separator: "/")
    self.username = guest ? "" : username
    self.workgroup = guest ? "" : workgroup.trimmingCharacters(in: .whitespacesAndNewlines)
    self.guest = guest
  }

  public static func isSMBDomain(_ id: String) -> Bool {
    id.hasPrefix(domainPrefix) && id.utf8.count == 68
      && id.utf8.dropFirst(4).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  public static func address(on server: NetworkShareAddress, selectingShare name: String) throws
    -> URL
  {
    guard server.shareProtocol == .smb,
      var components = URLComponents(url: server.address, resolvingAgainstBaseURL: false)
    else { throw NetworkShareAddress.AddressError.protocolMismatch }
    try checkName(name)
    components.path = "/\(name)"
    guard let address = components.url else {
      throw NetworkShareAddress.AddressError.invalidAddress
    }
    return address
  }

  public var domainID: String {
    let values = [host.lowercased(), String(port), share, rootPath, username, workgroup]
    let framed = values.map { "\($0.utf8.count):\($0)" }.joined()
    let digest = SHA256.hash(data: Data("\(guest):\(framed)".utf8))
    return Self.domainPrefix + digest.map { String(format: "%02x", $0) }.joined()
  }

  public var displayName: String {
    let name = rootPath.split(separator: "/").last.map(String.init) ?? share
    return "\(name) (SMB)"
  }

  public static func checkName(_ name: String) throws {
    let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
    guard !name.isEmpty, name != ".", name != "..",
      name.rangeOfCharacter(from: invalid) == nil
    else { throw MountError.invalidName }
  }
}

public enum SMBError: LocalizedError, Equatable {
  case shareRequired
  case noVisibleShares
  case cannotListShares
  case credentialsRequired
  case unavailable
  case authenticationFailed
  case permissionDenied
  case conflict

  public var errorDescription: String? {
    switch self {
    case .shareRequired:
      "共有一覧から選ぶか、サーバーのアドレスに共有名を続けて入力してください。"
    case .noVisibleShares:
      "接続できる共有が一覧にありません。共有名が分かる場合はアドレスに続けて入力してください。"
    case .cannotListShares:
      "このアカウントでは共有一覧を取得できません。共有名をアドレスに続けて入力してください。"
    case .credentialsRequired:
      "SMB のユーザー名を入力するか、ゲストで接続してください。"
    case .unavailable:
      "SMB 共有に接続できません。サーバーとこの Mac のネットワーク接続を確認してください。"
    case .authenticationFailed:
      "SMB の認証に失敗しました。ユーザー名、パスワード、接続先の設定を確認してください。"
    case .permissionDenied:
      "SMB 共有でこの操作を行う権限がありません。"
    case .conflict:
      "サーバー側で項目が変更されました。Finder で変更を確認してください。"
    }
  }
}
