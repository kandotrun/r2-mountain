import AppKit
import FileProvider
import MountainCore
import os

/// Manages saved SMB shares independently of the R2 domain.
@MainActor
final class SMBFinderDomains: ObservableObject {
  struct Share: Identifiable, Codable, Equatable, Sendable {
    let configuration: SMBConfiguration
    let showInFinder: Bool

    var id: String { configuration.domainID }
  }

  static let shared = SMBFinderDomains()

  @Published private(set) var shares: [Share]
  @Published private var statuses: [String: FinderStatus] = [:]

  private static let sharesKey = "smb.finder.shares"
  private static let legacyConfigurationKey = "smb.finder.configuration"
  private static let legacyEnabledKey = "smb.finder.enabled"
  private let log = Logger(subsystem: "run.kan.s3mountain", category: "smb-finder")
  private var isSaving = false
  private var refreshGeneration = 0
  private var polling: Task<Void, Never>?

  private init() {
    let defaults = UserDefaults.standard
    let decoder = JSONDecoder()
    if let data = defaults.data(forKey: Self.sharesKey),
      let saved = try? decoder.decode([Share].self, from: data)
    {
      var seen: Set<String> = []
      shares = saved.filter { seen.insert($0.id).inserted }
    } else if let data = defaults.data(forKey: Self.legacyConfigurationKey),
      let configuration = try? decoder.decode(SMBConfiguration.self, from: data)
    {
      // The old domain, its downloaded files and the Keychain entry all keep their IDs.
      shares = [
        Share(
          configuration: configuration, showInFinder: defaults.bool(forKey: Self.legacyEnabledKey))
      ]
    } else {
      shares = []
    }
    Task { await refresh() }
  }

  func status(for id: String) -> FinderStatus {
    guard shares.first(where: { $0.id == id })?.showInFinder == true else { return .off }
    return statuses[id] ?? .enabling
  }

  func save(
    _ candidate: SMBConfiguration, password: String, showInFinder: Bool,
    replacing previousID: String? = nil
  ) async throws {
    let share = Share(configuration: candidate, showInFinder: showInFinder)
    try await changeShares {
      let id = share.id
      let previous = shares.first { $0.id == (previousID ?? id) }
      if let previousID {
        guard previous != nil else { throw FinderError.missingShare }
        if previousID != id, shares.contains(where: { $0.id == id }) {
          throw FinderError.duplicateShare
        }
      }
      try await apply(share, password: password, replacing: previous)
    }
    signalChanges(for: share, credentialsChanged: true)
  }

  func remove(id: String) async throws {
    try await changeShares {
      guard let share = shares.first(where: { $0.id == id }) else { return }
      let remaining = shares.filter { $0.id != id }
      let encoded = try JSONEncoder().encode(remaining)
      let registered = try await registeredDomains(required: share.showInFinder)
      if let domain = registered.first(where: { $0.identifier.rawValue == id }) {
        try await removePreservingEdits(domain)
      }
      persist(remaining, encoded: encoded)
      clearSharedSettings(for: id)
    }
  }

  private func changeShares(_ change: () async throws -> Void) async throws {
    guard !isSaving else { throw FinderError.busy }
    isSaving = true
    refreshGeneration &+= 1
    defer { isSaving = false }
    do {
      try await change()
    } catch {
      await refreshStatuses(duringSave: true)
      throw error
    }
    await refreshStatuses(duringSave: true)
  }

  func refresh() async { await refreshStatuses() }

  private func refreshStatuses(duringSave: Bool = false) async {
    guard isSaving == duringSave else { return }
    refreshGeneration &+= 1
    let generation = refreshGeneration
    let mounted = shares.filter(\.showInFinder)
    guard !mounted.isEmpty else {
      statuses = [:]
      updatePolling()
      return
    }
    let refreshed: [String: FinderStatus]
    do {
      let domains = try await NSFileProviderManager.domains().map {
        FinderDomainState(id: $0.identifier.rawValue, userEnabled: $0.userEnabled)
      }
      refreshed = Dictionary(
        uniqueKeysWithValues: mounted.map { share in
          (share.id, FinderStatus(enabled: true, bucket: share.id, registered: domains))
        })
    } catch {
      refreshed = Dictionary(
        uniqueKeysWithValues: mounted.map {
          ($0.id, .failed("Finder に表示できません。\(error.localizedDescription)"))
        })
    }
    guard refreshGeneration == generation else { return }
    statuses = refreshed
    updatePolling()
  }

  func openInFinder(id: String) async throws {
    let url = try await rootURL(for: id)
    guard NSWorkspace.shared.open(url) else { throw FinderError.unavailable }
  }

  func rootURL(for id: String) async throws -> URL {
    let status = status(for: id)
    if status == .on(userEnabled: false) { throw FinderError.providerDisabled }
    if case .failed(let message) = status { throw FinderError.registrationFailed(message) }
    guard status.isAvailableInFinder, let share = shares.first(where: { $0.id == id }),
      let manager = NSFileProviderManager(for: Self.domain(for: share))
    else { throw FinderError.unavailable }
    return try await manager.getUserVisibleURL(for: .rootContainer)
  }

  func client(for id: String) throws -> SMBMountClient {
    guard let share = shares.first(where: { $0.id == id }) else { throw FinderError.missingShare }
    let configuration = share.configuration
    let password = configuration.guest ? "" : try Self.storedPassword(for: id)
    guard let password else { throw SMBError.authenticationFailed }
    return SMBMountClient(configuration: configuration, password: password)
  }

  private func apply(
    _ share: Share, password: String, replacing previous: Share?
  ) async throws {
    let candidate = share.configuration
    let id = share.id
    let next = updatedShares(with: share, replacing: previous?.id)
    let encoded = try JSONEncoder().encode(next)
    let oldConfiguration = SharedSMBConfiguration.load(domainID: id)
    let oldPassword = candidate.guest ? nil : try Self.storedPassword(for: id)
    let resolved = candidate.guest ? "" : (password.isEmpty ? oldPassword ?? "" : password)
    // Turning off Finder for an unchanged share works while the NAS is offline.
    if share.showInFinder || previous?.id != id || (!candidate.guest && oldPassword != resolved) {
      try await SMBMountClient(configuration: candidate, password: resolved).testConnection()
    }

    let registered = try await registeredDomains(
      required: share.showInFinder || previous?.showInFinder == true)
    let domainsToRemove = registered.filter { domain in
      let registeredID = domain.identifier.rawValue
      if registeredID == id { return !share.showInFinder }
      return registeredID == previous?.id
    }
    let shouldAdd = share.showInFinder && !registered.contains { $0.identifier.rawValue == id }
    var addedDomain: NSFileProviderDomain?
    do {
      if !candidate.guest { try Self.storePassword(resolved, for: id) }
      // The extension can start as soon as the domain is added.
      try SharedSMBConfiguration.save(candidate)
      if shouldAdd {
        let newDomain = Self.domain(for: share, avoiding: registered.map(\.displayName))
        statuses[id] = .enabling
        try await NSFileProviderManager.add(newDomain)
        addedDomain = newDomain
      }
      for domain in domainsToRemove {
        try await removePreservingEdits(domain)
      }
    } catch {
      if let addedDomain {
        do { try await removePreservingEdits(addedDomain) } catch let rollbackError {
          // The new domain is still registered. Keep it usable alongside the old share.
          log.error("Could not roll back an SMB File Provider domain.")
          let retained = updatedShares(with: share, replacing: id)
          if let data = try? JSONEncoder().encode(retained) { persist(retained, encoded: data) }
          throw rollbackError
        }
      }
      restore(oldConfiguration, password: oldPassword, domainID: id, guest: candidate.guest)
      throw error
    }

    persist(next, encoded: encoded)
    if let previous, previous.id != id { clearSharedSettings(for: previous.id) }
  }

  private func updatedShares(with share: Share, replacing id: String?) -> [Share] {
    guard let index = shares.firstIndex(where: { $0.id == id }) else { return shares + [share] }
    var updated = shares
    updated[index] = share
    return updated
  }

  private func persist(_ updated: [Share], encoded: Data) {
    UserDefaults.standard.set(encoded, forKey: Self.sharesKey)
    shares = updated
  }

  private func registeredDomains(required: Bool) async throws -> [NSFileProviderDomain] {
    if required { return try await NSFileProviderManager.domains() }
    return (try? await NSFileProviderManager.domains()) ?? []
  }

  private func clearSharedSettings(for id: String) {
    do {
      try SharedSMBConfiguration.remove(domainID: id)
      try SharedCredentials.deleteSMBPassword(domainID: id)
    } catch {
      log.error("Could not clear an SMB configuration.")
    }
  }

  private func restore(
    _ configuration: SMBConfiguration?, password: String?, domainID: String, guest: Bool
  ) {
    do {
      if let configuration {
        try SharedSMBConfiguration.save(configuration)
      } else {
        try SharedSMBConfiguration.remove(domainID: domainID)
      }
      if !guest {
        if let password {
          try SharedCredentials.saveSMBPassword(password, domainID: domainID)
        } else {
          try SharedCredentials.deleteSMBPassword(domainID: domainID)
        }
      }
    } catch {
      log.error("Could not restore the previous SMB configuration.")
    }
  }

  private static func storedPassword(for id: String) throws -> String? {
    do {
      return try SharedCredentials.smbPassword(domainID: id)
    } catch let failure as SharedCredentials.Failure {
      throw CredentialError(status: failure.status)
    }
  }

  private static func storePassword(_ password: String, for id: String) throws {
    do {
      try SharedCredentials.saveSMBPassword(password, domainID: id)
    } catch let failure as SharedCredentials.Failure {
      throw CredentialError(status: failure.status)
    }
  }

  private func removePreservingEdits(_ domain: NSFileProviderDomain) async throws {
    let preserved = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
    guard let preserved,
      let files = try? FileManager.default.contentsOfDirectory(atPath: preserved.path),
      !files.isEmpty
    else { return }
    NSWorkspace.shared.activateFileViewerSelecting([preserved])
  }

  private func updatePolling() {
    guard statuses.values.contains(where: \.isAvailableInFinder) else {
      polling?.cancel()
      polling = nil
      return
    }
    guard polling == nil else { return }
    polling = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(90)) } catch { return }
        await self?.probeActiveShares()
      }
    }
  }

  private func probeActiveShares() async {
    guard !isSaving else { return }
    // A NAS can return while the Mac stays on the same LAN. Probe each share independently.
    await withTaskGroup(of: Share?.self) { group in
      for share in shares where status(for: share.id).isAvailableInFinder {
        guard let client = try? client(for: share.id) else { continue }
        group.addTask {
          do {
            try await client.testConnection()
            return share
          } catch {
            // File Provider retains dirty files and retries after a successful probe.
            return nil
          }
        }
      }
      for await share in group {
        guard let share, !Task.isCancelled, !isSaving, shares.contains(share) else { continue }
        signalChanges(for: share, credentialsChanged: false)
      }
    }
  }

  private func signalChanges(for share: Share, credentialsChanged: Bool) {
    guard status(for: share.id).isAvailableInFinder,
      let manager = NSFileProviderManager(for: Self.domain(for: share))
    else { return }
    if credentialsChanged {
      manager.signalErrorResolved(NSFileProviderError(.notAuthenticated)) { _ in }
    }
    manager.signalErrorResolved(NSFileProviderError(.serverUnreachable)) { _ in }
    manager.signalEnumerator(for: .workingSet) { _ in }
  }

  private static func domain(for share: Share, avoiding displayNames: [String] = [])
    -> NSFileProviderDomain
  {
    let name = share.configuration.displayName
    let used = Set(displayNames.map(normalizedDisplayName))
    var availableName = name
    if used.contains(normalizedDisplayName(name)) {
      let namespacedName = "\(name) [\(share.id.dropFirst(4).prefix(8))]"
      availableName = namespacedName
      var ordinal = 2
      while used.contains(normalizedDisplayName(availableName)) {
        availableName = "\(namespacedName) \(ordinal)"
        ordinal += 1
      }
    }
    let domain = NSFileProviderDomain(
      identifier: NSFileProviderDomainIdentifier(rawValue: share.id),
      displayName: availableName)
    domain.supportsSyncingTrash = false
    #if DEBUG
      domain.testingModes = [.alwaysEnabled]
    #endif
    return domain
  }

  private static func normalizedDisplayName(_ name: String) -> String {
    // File Provider removes whitespace from the directory names under CloudStorage.
    name.filter { !$0.isWhitespace }.folding(
      options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
  }

  private enum FinderError: LocalizedError {
    case busy
    case missingShare
    case duplicateShare
    case providerDisabled
    case registrationFailed(String)
    case unavailable

    var errorDescription: String? {
      switch self {
      case .busy: "SMB の設定を保存中です。"
      case .missingShare: "この SMB 共有は保存されていません。"
      case .duplicateShare: "この SMB 共有はすでに保存されています。"
      case .providerDisabled: "システム設定で R2 Mountain のファイルプロバイダをオンにしてください。"
      case .registrationFailed(let message): message
      case .unavailable: "SMB 共有を Finder で開けませんでした。"
      }
    }
  }
}
