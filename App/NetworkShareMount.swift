import Foundation
import MountainCore
import NetFS

enum NetworkShareMount {
  static func mount(_ share: NetworkShareAddress) async throws -> URL {
    guard let sourceName = share.nfsSourceName else {
      throw NetworkShareAddress.AddressError.protocolMismatch
    }
    return try await Task.detached(priority: .userInitiated) {
      let openOptions = CFDictionaryCreateMutableCopy(
        nil, 0, ["UIOption": "AllowUI"] as CFDictionary)
      var paths: Unmanaged<CFArray>?
      let status = NetFSMountURLSync(
        share.mountURL as CFURL, nil, nil, nil, openOptions, nil, &paths)
      let mountPaths = paths?.takeRetainedValue() as? [String]

      if status == -128 { throw CancellationError() }
      guard status == 0 || status == EEXIST else { throw MountError.mountFailed(status) }
      let reportedPath = mountPaths?.first(where: { $0.hasPrefix("/") })
      let path = try resolveNFSMount(
        at: reportedPath, sourceName: sourceName, expectedPort: share.address.port ?? 2049)
      return URL(fileURLWithPath: path, isDirectory: true)
    }.value
  }

  private static func resolveNFSMount(
    at path: String?, sourceName: String, expectedPort: Int
  ) throws -> String {
    let command = Process()
    let output = Pipe()
    command.executableURL = URL(fileURLWithPath: "/usr/bin/nfsstat")
    command.arguments = ["-f", "JSON", "-m"] + (path.map { [$0] } ?? [])
    command.standardOutput = output
    command.standardError = FileHandle.nullDevice

    do { try command.run() } catch { throw MountError.unknownNFSVersion }
    let report = output.fileHandleForReading.readDataToEndOfFile()
    command.waitUntilExit()
    // NetFS can return no path when it reuses an existing NFS mount.
    let requestedSource = path == nil ? sourceName : nil
    guard command.terminationStatus == 0,
      let parameters = NFSMountParameters(report: report, sourceName: requestedSource)
    else { throw MountError.unknownNFSVersion }
    guard parameters.version == "4.1" else {
      throw MountError.unexpectedNFSVersion(parameters.version)
    }
    guard parameters.port == expectedPort else {
      throw MountError.unexpectedNFSPort(parameters.port)
    }
    return parameters.mountPoint
  }

  private enum MountError: LocalizedError {
    case mountFailed(Int32)
    case unknownNFSVersion
    case unexpectedNFSVersion(String)
    case unexpectedNFSPort(Int)

    var errorDescription: String? {
      switch self {
      case .mountFailed(let code):
        "共有に接続できませんでした。サーバーのアドレス、アクセス権、ネットワークを確認してください（エラー \(code)）。"
      case .unknownNFSVersion:
        "接続した共有の NFS バージョンを確認できませんでした。"
      case .unexpectedNFSVersion(let version):
        "この共有は NFS \(version) でマウントされています。Finder から取り出してから NFS 4.1 で接続してください。"
      case .unexpectedNFSPort(let port):
        "この共有はポート \(port) でマウントされています。Finder から取り出してから接続し直してください。"
      }
    }
  }
}
