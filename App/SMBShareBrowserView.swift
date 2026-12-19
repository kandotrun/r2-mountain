import AppKit
import MountainCore
import SwiftUI

struct SMBShareBrowserView: View {
  let share: SMBFinderDomains.Share
  @ObservedObject var finder: SMBFinderDomains
  @State private var location = Location()
  @State private var generation = 0
  @State private var state = LoadState.loading
  @State private var selection: Entry.ID?
  @State private var openError: String?

  private var request: Request {
    Request(
      shareID: share.id, location: location, generation: generation,
      usesFileProvider: finder.status(for: share.id).isAvailableInFinder)
  }

  var body: some View {
    let request = request
    content(for: request)
      .safeAreaInset(edge: .top, spacing: 0) {
        VStack(spacing: 0) {
          navigationBar
          if let openError {
            Label(openError, systemImage: "exclamationmark.triangle")
              .font(.callout)
              .foregroundStyle(.orange)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal, 14)
              .padding(.bottom, 8)
          }
          Divider()
        }
      }
      .task(id: request) { await load(request) }
  }

  private var navigationBar: some View {
    HStack(spacing: 12) {
      Button {
        navigate(to: Location(components: Array(location.components.dropLast())))
      } label: {
        Label("上のフォルダ", systemImage: "arrow.up")
      }
      .labelStyle(.iconOnly)
      .help("上のフォルダ")
      .keyboardShortcut(.upArrow, modifiers: .command)
      .disabled(location.components.isEmpty)

      ScrollView(.horizontal) {
        HStack(spacing: 6) {
          Button(share.configuration.displayName) { navigate(to: Location()) }
            .foregroundStyle(location.components.isEmpty ? .primary : .secondary)
          ForEach(location.components.indices, id: \.self) { index in
            Image(systemName: "chevron.forward")
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.tertiary)
              .accessibilityHidden(true)
            Button(location.components[index]) {
              navigate(to: Location(components: Array(location.components.prefix(index + 1))))
            }
          }
        }
        .lineLimit(1)
      }
      .scrollIndicators(.hidden)

      Button(action: reload) { Label("再読み込み", systemImage: "arrow.clockwise") }
        .labelStyle(.iconOnly)
        .help("再読み込み")
        .keyboardShortcut("r", modifiers: .command)
      if request.usesFileProvider {
        Button(action: openInFinder) { Label("Finder で開く", systemImage: "finder") }
          .labelStyle(.iconOnly)
          .help("Finder で開く")
      }
    }
    .buttonStyle(.borderless)
    .font(.callout)
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
  }

  @ViewBuilder private func content(for request: Request) -> some View {
    switch state {
    case .loaded(let loaded, let entries) where loaded == request:
      if entries.isEmpty {
        ContentUnavailableView("このフォルダは空です", systemImage: "folder")
      } else {
        entryTable(entries)
      }
    case .failed(let failed, let message) where failed == request:
      ContentUnavailableView {
        Label("フォルダを読み込めません", systemImage: "exclamationmark.triangle")
      } description: {
        Text(message)
      } actions: {
        Button("再読み込み", action: reload)
      }
    default:
      ProgressView("読み込み中…")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func entryTable(_ entries: [Entry]) -> some View {
    Table(entries, selection: $selection) {
      TableColumn("名前") { entry in
        Label {
          Text(entry.metadata.name).lineLimit(1).truncationMode(.middle)
        } icon: {
          Image(nsImage: FileIcons.icon(for: entry.metadata))
            .resizable()
            .frame(width: 18, height: 18)
        }
      }
      .width(min: 140, ideal: 270)
      TableColumn("サイズ") { entry in
        Text(
          entry.metadata.size.map {
            ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
          }
            ?? "—"
        )
        .monospacedDigit()
        .foregroundStyle(.secondary)
      }
      .width(min: 64, ideal: 84)
      TableColumn("変更日") { entry in
        Text(entry.metadata.lastModified?.formatted(date: .abbreviated, time: .shortened) ?? "—")
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      .width(min: 120, ideal: 160)
    }
    .tableStyle(.inset)
    .contextMenu(forSelectionType: Entry.ID.self) { selected in
      if let entry = selectedEntry(selected, in: entries) {
        Button("開く") { open(entry) }
      }
    } primaryAction: { selected in
      if let entry = selectedEntry(selected, in: entries) { open(entry) }
    }
  }

  private func selectedEntry(_ ids: Set<Entry.ID>, in entries: [Entry]) -> Entry? {
    guard ids.count == 1, let id = ids.first else { return nil }
    return entries.first { $0.id == id }
  }

  private func navigate(to destination: Location) {
    guard destination != location else { return }
    selection = nil
    openError = nil
    location = destination
  }

  private func reload() {
    openError = nil
    generation += 1
  }

  private func open(_ entry: Entry) {
    openError = nil
    if entry.metadata.kind == .folder {
      navigate(to: Location(components: location.components + [entry.metadata.name]))
    } else if let url = entry.projectedURL, request.usesFileProvider {
      if !NSWorkspace.shared.open(url) {
        openError = "ファイルを開けませんでした。"
      }
    } else {
      openError = "ファイルを開くには、接続設定で「Finder に表示」をオンにしてください。"
    }
  }

  private func openInFinder() {
    openError = nil
    let current = request
    Task {
      do {
        let root = try await finder.rootURL(for: current.shareID)
        guard current == request else { return }
        let folder = current.location.projectedURL(in: root)
        if !NSWorkspace.shared.open(folder) { openError = "フォルダを Finder で開けませんでした。" }
      } catch {
        if current == request { openError = UploadViewModel.userMessage(for: error) }
      }
    }
  }

  private func load(_ request: Request) async {
    guard !Task.isCancelled, request == self.request else { return }
    state = .loading
    do {
      let entries: [Entry]
      if request.usesFileProvider {
        let root = try await finder.rootURL(for: request.shareID)
        entries = try await Self.projectedEntries(root: root, location: request.location)
      } else {
        let client = try finder.client(for: request.shareID)
        entries = try await client.list(folderKey: request.location.prefix)
          .filter { !$0.name.hasPrefix(".") }
          .map { Entry(metadata: $0, projectedURL: nil) }
      }
      guard !Task.isCancelled, request == self.request else { return }
      state = .loaded(request, entries.sorted(by: Entry.isOrderedBefore))
    } catch {
      guard !Task.isCancelled, request == self.request else { return }
      state = .failed(request, UploadViewModel.userMessage(for: error))
    }
  }

  private nonisolated static func projectedEntries(root: URL, location: Location) async throws
    -> [Entry]
  {
    // Enumerating a File Provider folder can wait on fileproviderd and the NAS.
    let operation = Task.detached(priority: .userInitiated) {
      let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        .contentModificationDateKey,
      ]
      let folder = location.projectedURL(in: root)
      let urls = try FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
      return try urls.compactMap { url -> Entry? in
        try Task.checkCancellation()
        let name = url.lastPathComponent
        guard (try? SMBConfiguration.checkName(name)) != nil,
          let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true,
          values.isDirectory == true || values.isRegularFile == true
        else { return nil }

        let isFolder = values.isDirectory == true
        let metadata = RemoteEntry(
          key: location.prefix + name + (isFolder ? "/" : ""), name: name,
          kind: isFolder ? .folder : .file, size: isFolder ? nil : values.fileSize.map(Int64.init),
          lastModified: values.contentModificationDate)
        return Entry(metadata: metadata, projectedURL: url)
      }
    }
    return try await withTaskCancellationHandler {
      try await operation.value
    } onCancel: {
      operation.cancel()
    }
  }

  private struct Entry: Identifiable, Sendable {
    let metadata: RemoteEntry
    let projectedURL: URL?

    var id: Data { Data(metadata.key.utf8) }

    static func isOrderedBefore(_ lhs: Self, _ rhs: Self) -> Bool {
      if lhs.metadata.kind != rhs.metadata.kind { return lhs.metadata.kind == .folder }
      let order = lhs.metadata.name.localizedStandardCompare(rhs.metadata.name)
      return order == .orderedSame
        ? lhs.id.lexicographicallyPrecedes(rhs.id)
        : order == .orderedAscending
    }
  }

  private struct Location: Equatable, Sendable {
    var components: [String] = []

    var prefix: String { components.isEmpty ? "" : components.joined(separator: "/") + "/" }

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.prefix.utf8.elementsEqual(rhs.prefix.utf8)
    }

    func projectedURL(in root: URL) -> URL {
      components.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
    }
  }

  private struct Request: Equatable {
    let shareID: String
    let location: Location
    let generation: Int
    let usesFileProvider: Bool
  }

  private enum LoadState {
    case loading
    case loaded(Request, [Entry])
    case failed(Request, String)
  }
}
