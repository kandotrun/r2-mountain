import FileProvider
import MountainCore
import UniformTypeIdentifiers

enum SMBFileOperations {
  static func create(
    _ template: NSFileProviderItem, contents: URL?, mayExist: Bool, service: MountService,
    progress: Progress
  ) async throws -> ItemRecord? {
    let parentID = template.parentItemIdentifier
    let templateID = template.itemIdentifier.rawValue
    let filename = template.filename
    let isFolder = template.contentType?.conforms(to: .directory) == true
    try SMBConfiguration.checkName(filename)

    return try await service.withSMBMutation { client in
      let parent = try await service.record(parentID)
      guard parent.isFolder else { throw MountError.notFound }
      let key = parent.key + filename + (isFolder ? "/" : "")
      let existing = await service.store.record(key: key)
      let metadata: SMBItemMetadata
      do {
        if isFolder {
          if mayExist, let found = try await client.stat(key: key), found.isFolder {
            metadata = found
          } else {
            try await client.createFolder(key: key)
            guard let created = try await client.stat(key: key) else { throw MountError.notFound }
            metadata = created
          }
        } else {
          if mayExist && contents == nil {
            guard var existing, let remote = try await client.stat(key: key), !remote.isFolder
            else { return nil }
            update(&existing, with: remote)
            try await service.store.upsert(existing)
            return existing
          }
          let file: URL
          if let contents {
            file = contents
          } else {
            file = try await service.temporaryFile()
            try Data().write(to: file)
          }
          defer { if contents == nil { try? FileManager.default.removeItem(at: file) } }
          metadata = try await client.upload(
            file: file, key: key, jobID: "create:\(templateID)", expectedVersion: nil
          ) { progress.completedUnitCount = $0 }
        }
      } catch MountError.alreadyExists {
        throw await service.collision(at: key, in: parent)
      }
      var record = ItemRecord(
        id: existing?.id ?? UUID().uuidString, key: key, parentID: parent.id, name: filename,
        isFolder: isFolder)
      update(&record, with: metadata)
      try await service.store.upsert(record)
      await service.touch(parent.id)
      return record
    }
  }

  static func modify(
    _ item: NSFileProviderItem, baseVersion tag: String?,
    changedFields: NSFileProviderItemFields, contents: URL?, service: MountService,
    progress: Progress
  ) async throws -> ItemRecord {
    let id = item.itemIdentifier
    let parentID = item.parentItemIdentifier
    let filename = item.filename
    let wantsMove =
      changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier)
    let wantsContents = changedFields.contains(.contents)
    guard id != .rootContainer, parentID != .trashContainer else {
      throw MountService.permanentlyUnsupported
    }

    return try await service.withSMBMutation { client in
      var record = try await service.record(id)
      var expectedVersion = tag
      if wantsContents, let edit = await service.smbMovedEdit(for: record.id),
        edit.baseVersion == tag, edit.destination.utf8.elementsEqual(record.key.utf8)
      {
        expectedVersion = edit.movedVersion
      }
      if wantsMove {
        try SMBConfiguration.checkName(filename)
        let parent = try await service.record(parentID)
        guard parent.isFolder else { throw MountError.notFound }
        let key = parent.key + filename + (record.isFolder ? "/" : "")
        if !key.utf8.elementsEqual(record.key.utf8) {
          if record.isFolder, parent.key.lowercased().hasPrefix(record.key.lowercased()) {
            throw MountService.permanentlyUnsupported
          }
          guard let beforeMove = expectedVersion else { throw SMBError.conflict }
          let metadata: SMBItemMetadata
          do {
            metadata = try await client.move(
              from: record.key, to: key, expectedVersion: beforeMove)
          } catch MountError.alreadyExists {
            throw await service.collision(at: key, in: parent, excluding: record.id)
          }
          if wantsContents, contents != nil, let tag {
            try await service.saveSMBMovedEdit(
              .init(baseVersion: tag, destination: key, movedVersion: metadata.version),
              for: record.id)
          }
          try await service.store.move(
            id: record.id, toKey: key, parentID: parent.id, name: filename)
          record.key = key
          record.parentID = parent.id
          record.name = filename
          update(&record, with: metadata)
          try await service.store.upsert(record)
          expectedVersion = metadata.version
        }
      }
      if wantsContents, !record.isFolder, let contents {
        guard let expectedVersion else { throw SMBError.conflict }
        let attributes = try FileManager.default.attributesOfItem(atPath: contents.path)
        progress.totalUnitCount = max(1, (attributes[.size] as? NSNumber)?.int64Value ?? 1)
        let metadata = try await client.upload(
          file: contents, key: record.key, jobID: "modify:\(record.id):\(tag ?? "")",
          expectedVersion: expectedVersion
        ) { progress.completedUnitCount = $0 }
        update(&record, with: metadata)
        try await service.store.upsert(record)
        await service.clearSMBMovedEdit(for: record.id)
      }
      await service.touch(record.parentID)
      return record
    }
  }

  static func delete(
    _ identifier: NSFileProviderItemIdentifier, baseVersion tag: String?,
    recursive: Bool, service: MountService
  ) async throws {
    let id = identifier.recordID
    guard id != ItemRecord.rootID else { throw MountService.permanentlyUnsupported }
    try await service.withSMBMutation { client in
      guard let record = await service.store.record(id: id) else { return }
      if record.isFolder && recursive {
        try await deleteKnownTree(record, expectedVersion: tag, client: client, service: service)
      } else {
        guard let tag else { throw SMBError.conflict }
        try await client.delete(key: record.key, folder: record.isFolder, expectedVersion: tag)
      }
      try await service.store.remove(id: id)
      await service.clearSMBMovedEdit(for: id)
    }
  }

  /// Build the full plan before removing anything. New files must be shown in Finder before
  /// a recursive deletion can include them. The server's rmdir rejects new children at commit.
  private static func deleteKnownTree(
    _ root: ItemRecord, expectedVersion: String?, client: SMBMountClient, service: MountService
  ) async throws {
    guard let remote = try await client.stat(key: root.key) else { return }
    guard remote.isFolder, remote.version == expectedVersion else { throw SMBError.conflict }
    var plan = [root]
    var index = 0
    while index < plan.count {
      let folder = plan[index]
      index += 1
      guard folder.isFolder else { continue }
      let known = await service.store.children(of: folder.id)
      let current = try await client.list(folderKey: folder.key)
      for entry in current {
        guard let child = known.first(where: { $0.key.utf8.elementsEqual(entry.key.utf8) }),
          child.isFolder == (entry.kind == .folder),
          child.isFolder || (child.eTag != nil && child.eTag == entry.eTag)
        else {
          service.signalWorkingSet()
          throw NSFileProviderError(.directoryNotEmpty)
        }
        plan.append(child)
      }
    }
    for record in plan.reversed() {
      try await client.delete(
        key: record.key, folder: record.isFolder,
        expectedVersion: record.isFolder ? nil : record.eTag)
    }
  }

  private static func update(_ record: inout ItemRecord, with metadata: SMBItemMetadata) {
    record.size = record.isFolder ? nil : metadata.size
    record.eTag = metadata.version
    record.modified = metadata.modified
  }
}
