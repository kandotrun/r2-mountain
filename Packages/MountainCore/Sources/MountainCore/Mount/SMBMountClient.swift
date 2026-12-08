import CryptoKit
import Foundation
import SwiftSMB

public struct SMBItemMetadata: Codable, Equatable, Sendable {
  public let isFolder: Bool
  public let size: Int64
  public let version: String
  public let modified: Date
  /// Identity held across an SMB rename, which may update the change timestamp.
  public let fingerprint: String
  fileprivate let hasFileIdentity: Bool

  fileprivate init?(_ stat: SMB.Stat) {
    guard stat.type == .file || stat.type == .directory,
      !stat.attributes.contains(.reparsePoint),
      let size = Int64(exactly: stat.size)
    else { return nil }
    isFolder = stat.type == .directory
    self.size = size
    modified = stat.modificationTime
    hasFileIdentity = stat.inode != 0
    let facts = [
      String(stat.inode), String(isFolder), String(size),
      String(stat.birthTimeSeconds), String(stat.birthTimeNanoseconds),
      String(stat.modificationTimeSeconds), String(stat.modificationTimeNanoseconds),
    ]
    fingerprint = facts.joined(separator: ":")
    // Samba can report different DOS attributes after a rename (for example, HIDDEN for a dotfile).
    version =
      (facts + [
        String(stat.attributes.rawValue), String(stat.changeTimeSeconds),
        String(stat.changeTimeNanoseconds),
      ]).joined(separator: ":")
  }

  fileprivate func matchesAfterRename(_ other: SMBItemMetadata) -> Bool {
    fingerprint == other.fingerprint
  }
}

/// Direct SMB operations used by the Finder domain. SMB names are relative to the configured
/// share. Finder owns the local download cache and retries operations after a disconnect.
public actor SMBMountClient {
  private struct UploadIntent: Codable {
    let destination: String
    let expectedVersion: String?
    let digest: String
    let stage: String
    let backup: String
    var staged: SMBItemMetadata?
    var original: SMBItemMetadata?
  }

  private struct CompletedUpload: Codable {
    let destination: String
    let expectedVersion: String?
    let digest: String
    let result: SMBItemMetadata
  }

  private let configuration: SMBConfiguration
  private let password: String
  private let journalDirectory: URL
  private var mutationInProgress = false
  private var mutationWaiters: [CheckedContinuation<Void, Never>] = []

  public init(configuration: SMBConfiguration, password: String, journalDirectory: URL? = nil) {
    self.configuration = configuration
    self.password = password
    self.journalDirectory =
      journalDirectory
      ?? FileManager.default.temporaryDirectory.appendingPathComponent(
        "R2MountainSMB/\(configuration.domainID)", isDirectory: true)
  }

  public static func availableShares(
    on address: NetworkShareAddress, username: String, workgroup: String, password: String,
    guest: Bool
  ) async throws -> [String] {
    guard address.shareProtocol == .smb, let host = address.address.host(percentEncoded: false)
    else { throw NetworkShareAddress.AddressError.protocolMismatch }
    let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
    let workgroup = workgroup.trimmingCharacters(in: .whitespacesAndNewlines)
    guard guest || !username.isEmpty else { throw SMBError.credentialsRequired }
    let server = SMB.Server(
      host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
      port: address.address.port ?? 445)
    let credentials = Self.credentials(
      username: username, workgroup: workgroup, password: password, guest: guest)
    let shares: [SMB.Share]
    do {
      shares = try await SMB.listShares(
        server: server, credentials: credentials, configuration: SMB.Configuration(timeout: 15))
    } catch let error as SMB.Error {
      let failure = map(error, connecting: false)
      if (failure as? SMBError) == .permissionDenied { throw SMBError.cannotListShares }
      throw failure
    }
    let names = Set(
      shares.filter { $0.kind == .diskTree }.map(\.name).filter {
        (try? SMBConfiguration.checkName($0)) != nil
      })
    guard !names.isEmpty else { throw SMBError.noVisibleShares }
    return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  public func testConnection() async throws {
    try await withConnection { connection in
      _ = try await connection.listDirectory(at: self.configuration.rootPath)
    }
  }

  public func list(folderKey: String) async throws -> [RemoteEntry] {
    let path = try remotePath(folderKey, allowsRoot: true)
    let prefix =
      folderKey.isEmpty
      ? "" : folderKey.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
    return try await withConnection { connection in
      let entries = try await connection.listDirectory(at: path)
      let hidden = self.stagingPaths()
      let visibleNames = Set(entries.map(\.name))
      return entries.compactMap { entry in
        guard (try? SMBConfiguration.checkName(entry.name)) != nil,
          let metadata = SMBItemMetadata(entry.stat)
        else { return nil }
        let remote = path.isEmpty ? entry.name : "\(path)/\(entry.name)"
        if let original = hidden[remote] {
          // Keep an orphaned backup visible when it is the only surviving copy of the original.
          // Namespace changes made by a disconnected writer must never be hidden permanently.
          guard let original = original,
            let name = original.split(separator: "/").last.map(String.init),
            !visibleNames.contains(name)
          else { return nil }
        }
        let key = prefix + entry.name + (metadata.isFolder ? "/" : "")
        return RemoteEntry(
          key: key, name: entry.name, kind: metadata.isFolder ? .folder : .file,
          size: metadata.isFolder ? nil : metadata.size, lastModified: metadata.modified,
          eTag: metadata.version)
      }
    }
  }

  public func stat(key: String) async throws -> SMBItemMetadata? {
    let path = try remotePath(key, allowsRoot: true)
    return try await withConnection { try await Self.stat(path, on: $0) }
  }

  public func download(
    key: String, to target: URL, expectedVersion: String? = nil,
    progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> SMBItemMetadata {
    let path = try remotePath(key)
    return try await withConnection { connection in
      guard let before = try await Self.stat(path, on: connection), !before.isFolder else {
        throw MountError.notFound
      }
      try Self.check(expectedVersion, in: before)
      let staging = target.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
      let manager = FileManager.default
      defer { try? manager.removeItem(at: staging) }
      try await connection.downloadFile(remote: path, local: staging) { completed, _, _, _ in
        progress(Int64(clamping: completed))
        return true
      }
      guard let after = try await Self.stat(path, on: connection), before.version == after.version
      else { throw SMBError.conflict }
      if manager.fileExists(atPath: target.path) {
        _ = try manager.replaceItemAt(target, withItemAt: staging, options: .usingNewMetadataOnly)
      } else {
        try manager.moveItem(at: staging, to: target)
      }
      return after
    }
  }

  /// A nil expected version creates a file without replacing an existing item. Replacement
  /// first uploads to a sibling path, and keeps enough state to recover an interrupted rename.
  public func upload(
    file: URL, key: String, jobID: String, expectedVersion: String?,
    progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> SMBItemMetadata {
    guard !key.hasSuffix("/") else { throw MountError.invalidName }
    let destination = try remotePath(key)
    let journal = try journalURL(for: jobID)
    let identity = try SourceIdentity.read(file)
    let digest = try Self.digest(file, identity: identity)
    await acquireMutation()
    defer { releaseMutation() }
    try Task.checkCancellation()
    return try await withConnection { connection in
      var intent = try self.loadIntent(at: journal)
      if let done = try self.loadCompleted(for: journal),
        done.destination.utf8.elementsEqual(destination.utf8), done.digest == digest,
        done.expectedVersion == expectedVersion
      {
        guard let current = try await Self.stat(destination, on: connection),
          current.version == done.result.version
        else { throw SMBError.conflict }
        if let intent {
          try await self.finish(intent, result: current, at: journal, on: connection)
        }
        progress(identity.size)
        return current
      }
      if let saved = intent,
        !saved.destination.utf8.elementsEqual(destination.utf8)
          || saved.digest != digest || saved.expectedVersion != expectedVersion
      {
        _ = try await self.restore(saved, on: connection)
        try self.removeIntent(at: journal)
        intent = nil
      }

      let previous = intent
      var pending =
        previous
        ?? Self.makeIntent(
          destination: destination, expectedVersion: expectedVersion, digest: digest)
      if let staged = pending.staged,
        let result = try await Self.stat(destination, on: connection),
        result.hasFileIdentity, result.matchesAfterRename(staged),
        try await Self.stat(pending.stage, on: connection) == nil
      {
        try await self.finish(pending, result: result, at: journal, on: connection)
        progress(identity.size)
        return result
      }

      if pending.staged == nil {
        if previous != nil, try await Self.stat(pending.stage, on: connection) != nil {
          // Its upload may have stopped before the stage was recorded as complete.
          try await connection.removeFile(at: pending.stage)
        }
        let original = try await Self.stat(destination, on: connection)
        if let expectedVersion {
          guard let original, !original.isFolder else { throw SMBError.conflict }
          try Self.check(expectedVersion, in: original)
          pending.original = original
        } else if original != nil {
          throw MountError.alreadyExists
        }
        try self.save(pending, at: journal)
        try await connection.uploadFile(
          local: file, remote: pending.stage, options: [.create, .exclusive],
          makePath: false, atomic: false
        ) { completed, _, _, _ in
          progress(Int64(clamping: completed))
          return true
        }
        try identity.verify(file)
        guard let staged = try await Self.stat(pending.stage, on: connection),
          !staged.isFolder, staged.size == identity.size
        else { throw SMBError.conflict }
        pending.staged = staged
        try self.save(pending, at: journal)
      }
      return try await self.publish(pending, journal: journal, on: connection)
    }
  }

  public func createFolder(key: String) async throws {
    let path = try remotePath(key)
    await acquireMutation()
    defer { releaseMutation() }
    try Task.checkCancellation()
    try await withConnection { connection in
      try await connection.makeDirectory(at: path)
    }
  }

  public func move(
    from oldKey: String, to newKey: String, expectedVersion: String?
  ) async throws -> SMBItemMetadata {
    let oldPath = try remotePath(oldKey)
    let newPath = try remotePath(newKey)
    await acquireMutation()
    defer { releaseMutation() }
    try Task.checkCancellation()
    return try await withConnection { connection in
      guard let original = try await Self.stat(oldPath, on: connection) else {
        if let expectedVersion,
          let moved = try await Self.stat(newPath, on: connection),
          moved.hasFileIdentity, expectedVersion.hasPrefix(moved.fingerprint + ":")
        {
          return moved
        }
        throw MountError.notFound
      }
      try Self.check(expectedVersion, in: original)
      guard !oldPath.utf8.elementsEqual(newPath.utf8) else { return original }
      try await connection.move(from: oldPath, to: newPath)
      guard let moved = try await Self.stat(newPath, on: connection),
        moved.matchesAfterRename(original)
      else {
        try? await connection.move(from: newPath, to: oldPath)
        throw SMBError.conflict
      }
      return moved
    }
  }

  /// Directories are removed only when empty. A new server-side child must survive an offline
  /// delete based on an older Finder view.
  public func delete(key: String, folder: Bool, expectedVersion: String?) async throws {
    let path = try remotePath(key)
    await acquireMutation()
    defer { releaseMutation() }
    try Task.checkCancellation()
    try await withConnection { connection in
      guard let current = try await Self.stat(path, on: connection) else { return }
      guard current.isFolder == folder else { throw SMBError.conflict }
      try Self.check(expectedVersion, in: current)
      if folder {
        try await connection.removeDirectory(at: path)
      } else {
        try await connection.removeFile(at: path)
      }
    }
  }

  private func publish(
    _ pending: UploadIntent, journal: URL, on connection: SMB.Connection
  ) async throws -> SMBItemMetadata {
    guard let staged = pending.staged,
      let currentStage = try await Self.stat(pending.stage, on: connection),
      currentStage.version == staged.version
    else { throw SMBError.conflict }

    do {
      if let original = pending.original {
        if let backup = try await Self.stat(pending.backup, on: connection) {
          guard backup.matchesAfterRename(original) else { throw SMBError.conflict }
        } else {
          guard let current = try await Self.stat(pending.destination, on: connection),
            current.version == original.version
          else { throw SMBError.conflict }
          try await connection.move(from: pending.destination, to: pending.backup)
          guard let backup = try await Self.stat(pending.backup, on: connection),
            backup.matchesAfterRename(original)
          else { throw SMBError.conflict }
        }
      }
      try await connection.move(from: pending.stage, to: pending.destination)
      guard let result = try await Self.stat(pending.destination, on: connection),
        result.matchesAfterRename(staged)
      else { throw SMBError.conflict }
      try await finish(pending, result: result, at: journal, on: connection)
      return result
    } catch {
      // If publishing got disconnected halfway through, leave the journal for a later replay.
      // Restoring never replaces a destination created by somebody else.
      if let restored = try? await restore(pending, on: connection, keepStage: true),
        let original = pending.original, restored.matchesAfterRename(original)
      {
        var resumed = pending
        resumed.original = restored
        try? save(resumed, at: journal)
      }
      throw error
    }
  }

  private func finish(
    _ pending: UploadIntent, result: SMBItemMetadata, at journal: URL, on connection: SMB.Connection
  ) async throws {
    try saveCompleted(pending, result: result, for: journal)
    if let original = pending.original,
      let backup = try await Self.stat(pending.backup, on: connection),
      backup.matchesAfterRename(original)
    {
      try await connection.removeFile(at: pending.backup)
    }
    try removeIntent(at: journal)
  }

  private func restore(
    _ pending: UploadIntent, on connection: SMB.Connection, keepStage: Bool = false
  ) async throws -> SMBItemMetadata? {
    var restored: SMBItemMetadata?
    if let backup = try await Self.stat(pending.backup, on: connection) {
      if try await Self.stat(pending.destination, on: connection) == nil {
        try await connection.move(from: pending.backup, to: pending.destination)
        restored = try await Self.stat(pending.destination, on: connection)
      } else if let staged = pending.staged,
        let current = try await Self.stat(pending.destination, on: connection),
        current.hasFileIdentity, current.matchesAfterRename(staged),
        let original = pending.original, backup.matchesAfterRename(original)
      {
        try await connection.removeFile(at: pending.backup)
      } else {
        throw SMBError.conflict
      }
    }
    if !keepStage, let staged = pending.staged,
      let current = try await Self.stat(pending.stage, on: connection),
      staged.version == current.version
    {
      try await connection.removeFile(at: pending.stage)
    }
    return restored
  }

  private static func makeIntent(destination: String, expectedVersion: String?, digest: String)
    -> UploadIntent
  {
    let parent = destination.split(separator: "/").dropLast()
    let marker = ".r2-mountain-" + UUID().uuidString.lowercased()
    return UploadIntent(
      destination: destination, expectedVersion: expectedVersion, digest: digest,
      stage: (parent.map(String.init) + ["\(marker)-upload"]).joined(separator: "/"),
      backup: (parent.map(String.init) + ["\(marker)-backup"]).joined(separator: "/"))
  }

  private func journalURL(for jobID: String) throws -> URL {
    try FileManager.default.createDirectory(
      at: journalDirectory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let hash = SHA256.hash(data: Data(jobID.utf8))
    return journalDirectory.appendingPathComponent(Self.hex(hash) + ".json")
  }

  private func loadIntent(at url: URL) throws -> UploadIntent? {
    do {
      return try JSONDecoder().decode(UploadIntent.self, from: Data(contentsOf: url))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  private func save(_ intent: UploadIntent, at url: URL) throws {
    try JSONEncoder().encode(intent).write(to: url, options: .atomic)
  }

  private func completedURL(for journal: URL) -> URL {
    journalDirectory.appendingPathComponent("completed", isDirectory: true)
      .appendingPathComponent(journal.lastPathComponent)
  }

  private func loadCompleted(for journal: URL) throws -> CompletedUpload? {
    do {
      return try JSONDecoder().decode(
        CompletedUpload.self, from: Data(contentsOf: completedURL(for: journal)))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  /// Finder can repeat a committed upload if the extension stops before recording it locally.
  private func saveCompleted(_ intent: UploadIntent, result: SMBItemMetadata, for journal: URL)
    throws
  {
    let url = completedURL(for: journal)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let completed = CompletedUpload(
      destination: intent.destination, expectedVersion: intent.expectedVersion,
      digest: intent.digest, result: result)
    try JSONEncoder().encode(completed).write(to: url, options: .atomic)
  }

  private func removeIntent(at url: URL) throws {
    do { try FileManager.default.removeItem(at: url) } catch let error as CocoaError
      where error.code == .fileNoSuchFile
    {}
  }

  /// Non-nil values identify the original for backups. Stage files are always hidden.
  private func stagingPaths() -> [String: String?] {
    let urls =
      (try? FileManager.default.contentsOfDirectory(
        at: journalDirectory, includingPropertiesForKeys: nil)) ?? []
    var paths: [String: String?] = [:]
    for url in urls where url.pathExtension == "json" {
      guard let intent = try? loadIntent(at: url) else { continue }
      paths.updateValue(nil, forKey: intent.stage)
      if mutationInProgress {
        paths.updateValue(intent.destination, forKey: intent.backup)
      }
    }
    return paths
  }

  private static func check(_ expected: String?, in metadata: SMBItemMetadata) throws {
    if let expected, metadata.version != expected { throw SMBError.conflict }
  }

  private static func stat(_ path: String, on connection: SMB.Connection) async throws
    -> SMBItemMetadata?
  {
    do {
      let value = try await connection.stat(at: path)
      guard let metadata = SMBItemMetadata(value) else { throw MountError.invalidName }
      return metadata
    } catch let error as SMB.Error where error.posixCode == ENOENT {
      return nil
    }
  }

  private func remotePath(_ key: String, allowsRoot: Bool = false) throws -> String {
    if key.isEmpty {
      guard allowsRoot else { throw MountError.invalidName }
      return configuration.rootPath
    }
    let relative = key.hasSuffix("/") ? String(key.dropLast()) : key
    for part in relative.split(separator: "/", omittingEmptySubsequences: false) {
      try SMBConfiguration.checkName(String(part))
    }
    return configuration.rootPath.isEmpty ? relative : "\(configuration.rootPath)/\(relative)"
  }

  private static func digest(_ file: URL, identity: SourceIdentity) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var digest = SHA256()
    while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
      try Task.checkCancellation()
      digest.update(data: chunk)
    }
    try identity.verify(file)
    return hex(digest.finalize())
  }

  private static func hex(_ bytes: SHA256.Digest) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
  }

  private func acquireMutation() async {
    if !mutationInProgress {
      mutationInProgress = true
      return
    }
    await withCheckedContinuation { mutationWaiters.append($0) }
  }

  private func releaseMutation() {
    if mutationWaiters.isEmpty {
      mutationInProgress = false
    } else {
      mutationWaiters.removeFirst().resume()
    }
  }

  private func withConnection<Value: Sendable>(
    _ perform: (SMB.Connection) async throws -> Value
  ) async throws -> Value {
    let server = SMB.Server(host: configuration.host, port: configuration.port)
    let credentials = Self.credentials(
      username: configuration.username, workgroup: configuration.workgroup, password: password,
      guest: configuration.guest)
    let connection: SMB.Connection
    do {
      connection = try await SMB.connect(
        server: server, credentials: credentials, share: configuration.share,
        configuration: SMB.Configuration(timeout: 15))
    } catch let error as SMB.Error {
      throw Self.map(error, connecting: true)
    }

    defer { Task.detached { try? await connection.disconnect() } }
    do { return try await perform(connection) } catch let error as SMB.Error {
      throw Self.map(error, connecting: false)
    }
  }

  private static func credentials(
    username: String, workgroup: String, password: String, guest: Bool
  )
    -> SMB.Credentials
  {
    SMB.Credentials(
      user: guest ? "guest" : username, password: guest ? "" : password,
      domain: guest || workgroup.isEmpty ? nil : workgroup)
  }

  private static func map(_ error: SMB.Error, connecting: Bool) -> any Error {
    if case .ntStatus(let status, _, _, _) = error {
      switch status {
      case .logonFailure, .wrongPassword, .accountRestriction, .accountDisabled, .accountExpired,
        .accountLockedOut, .passwordExpired:
        return SMBError.authenticationFailed
      case .ioTimeout, .unexpectedNetworkError, .networkNameDeleted, .userSessionDeleted,
        .connectionDisconnected, .connectionReset, .connectionRefused, .networkUnreachable,
        .hostUnreachable:
        return SMBError.unavailable
      default: break
      }
    }
    switch error.posixCode {
    case EACCES, EPERM:
      return connecting ? SMBError.authenticationFailed : SMBError.permissionDenied
    case ENOENT: return MountError.notFound
    case EEXIST: return MountError.alreadyExists
    case ENOTEMPTY: return SMBError.conflict
    case ENETDOWN, ENETUNREACH, ENETRESET, ECONNABORTED, ECONNRESET, ENOTCONN,
      ETIMEDOUT, ECONNREFUSED, EHOSTUNREACH, EPIPE:
      return SMBError.unavailable
    default: return connecting ? SMBError.unavailable : error
    }
  }
}
