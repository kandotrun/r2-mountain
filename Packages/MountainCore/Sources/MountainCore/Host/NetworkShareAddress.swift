import Foundation

public struct NetworkShareAddress: Sendable {
  public enum ShareProtocol: String, Sendable {
    case smb
    case nfs
  }

  public let address: URL
  public let mountURL: URL
  public let shareProtocol: ShareProtocol
  public let nfsSourceName: String?

  public init(_ text: String, using shareProtocol: ShareProtocol) throws {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let share = try Self(text.contains("://") ? text : "\(shareProtocol.rawValue)://\(text)")
    guard share.shareProtocol == shareProtocol else { throw AddressError.protocolMismatch }
    self = share
  }

  public init(_ text: String) throws {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !Self.containsControlCharacters(text),
      var components = URLComponents(string: text),
      let scheme = components.scheme?.lowercased(),
      let shareProtocol = ShareProtocol(rawValue: scheme),
      let host = components.host, !host.isEmpty, !host.hasPrefix("-"),
      host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
      host.rangeOfCharacter(from: CharacterSet(charactersIn: "@/\\?#")) == nil,
      !Self.containsControlCharacters(host),
      !Self.containsControlCharacters(components.path),
      components.port.map((1...65535).contains) ?? true
    else { throw AddressError.invalidAddress }
    guard components.user == nil, components.password == nil else {
      throw AddressError.credentialsInAddress
    }
    guard components.query == nil, components.fragment == nil else {
      throw AddressError.optionsInAddress
    }
    components.scheme = shareProtocol.rawValue
    guard let address = components.url else { throw AddressError.invalidAddress }

    if shareProtocol == .nfs {
      if let decodedPath = components.path.removingPercentEncoding,
        Self.containsControlCharacters(decodedPath)
      {
        throw AddressError.invalidAddress
      }
      if components.path.isEmpty { components.path = "/" }
      nfsSourceName = "\(host):\(components.path)"
      // macOS's NFS plugin passes options in this query to mount_nfs.
      var options = "vers:4.1,retrycnt:0"
      if let port = components.port { options += ",port:\(port)" }
      components.query = "options=\(options)"
    } else {
      nfsSourceName = nil
    }
    guard let mountURL = components.url else { throw AddressError.invalidAddress }

    self.address = address
    self.mountURL = mountURL
    self.shareProtocol = shareProtocol
  }

  private static func containsControlCharacters(_ text: String) -> Bool {
    text.rangeOfCharacter(from: .controlCharacters) != nil
  }

  public enum AddressError: LocalizedError, Equatable {
    case invalidAddress
    case protocolMismatch
    case credentialsInAddress
    case optionsInAddress

    public var errorDescription: String? {
      switch self {
      case .invalidAddress:
        "smb:// または nfs:// で始まるアドレスを入力してください。"
      case .protocolMismatch:
        "選んだ接続方式に合うアドレスを入力してください。"
      case .credentialsInAddress:
        "ユーザー名とパスワードは、接続時に macOS の画面で入力してください。"
      case .optionsInAddress:
        "共有のアドレスを入力してください。URL のオプションと「#」以降は取り除いてください。"
      }
    }
  }
}

public struct NFSMountParameters: Sendable {
  public let version: String
  public let port: Int
  public let mountPoint: String

  private struct Mount: Decodable {
    let mountPoint: String
    let parameters: Parameters

    enum CodingKeys: String, CodingKey {
      case mountPoint = "Mount Point"
      case parameters = "Current mount parameters"
    }
  }

  private struct Parameters: Decodable {
    let options: [String]

    enum CodingKeys: String, CodingKey {
      case options = "NFS parameters"
    }
  }

  /// Uses the named mount when nfsstat returned more than one mount point.
  public init?(report data: Data, sourceName: String? = nil) {
    guard let report = try? JSONDecoder().decode([String: Mount].self, from: data) else {
      return nil
    }
    let entry: Mount?
    if let sourceName {
      entry = report[sourceName]
    } else {
      entry = report.count == 1 ? report.values.first : nil
    }
    guard let mount = entry, mount.mountPoint.hasPrefix("/"),
      let option = mount.parameters.options.first(where: { $0.hasPrefix("vers=") })
    else { return nil }
    let version = option.dropFirst("vers=".count)
    guard !version.isEmpty else { return nil }
    self.version = String(version)
    self.mountPoint = mount.mountPoint
    if let portOption = mount.parameters.options.first(where: { $0.hasPrefix("port=") }) {
      guard let port = Int(portOption.dropFirst("port=".count)) else { return nil }
      self.port = port
    } else {
      self.port = 2049
    }
  }
}
