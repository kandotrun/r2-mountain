import AppKit
import MountainCore
import SwiftUI

enum ConnectionType: String {
  case r2
  case smb
  case nfs

  static let preferenceKey = "connectionSettings.protocol"
}

struct SettingsView: View {
  @ObservedObject var model: UploadViewModel
  @ObservedObject private var finder = FileProviderDomains.shared
  @ObservedObject private var smbFinder = SMBFinderDomains.shared
  @AppStorage(ConnectionType.preferenceKey) private var savedType: ConnectionType = .r2
  @AppStorage("networkShare.lastAddress") private var legacyNetworkAddress = ""
  @AppStorage("networkShare.smbAddress") private var legacySMBAddress = ""
  @AppStorage("networkShare.nfsAddress") private var savedNFSAddress = ""
  @AppStorage("networkShare.smbGuest") private var legacySMBGuest = false
  @State private var connectionType: ConnectionType = .r2
  @State private var draft = SavedR2Settings.load()
  @State private var secret = ""
  @State private var smbDraftID: String?
  @State private var smbAddress = ""
  @State private var smbUsername = ""
  @State private var smbWorkgroup = ""
  @State private var smbPassword = ""
  @State private var smbShares: [String] = []
  @State private var showSMBInFinder = true
  @State private var nfsAddress = ""
  @State private var useGuest = false
  @State private var message: Feedback?
  @State private var saving = false
  @State private var confirmDelete = false
  @State private var confirmSMBRemoval = false

  private struct Feedback: Equatable {
    let text: String
    let succeeded: Bool
  }

  var body: some View {
    Form {
      destinationSettings
      if connectionType == .r2 {
        r2Credentials
        notificationSettings
        r2FinderSettings
        if model.hasSavedSecret {
          Section {
            Button("保存済みのシークレットを削除…", role: .destructive) { confirmDelete = true }
              .disabled(model.hasPendingJobs)
          }
        }
      } else if connectionType == .smb {
        if !useGuest { smbCredentials }
        smbFinderSettings
        if let editingSMB {
          Section {
            Button("保存済みの共有を削除…", role: .destructive) { confirmSMBRemoval = true }
              .disabled(saving)
          }
          .confirmationDialog(
            "「\(editingSMB.configuration.displayName)」を削除しますか？", isPresented: $confirmSMBRemoval
          ) {
            Button("共有を削除", role: .destructive) { removeSMB(id: editingSMB.id) }
          } message: {
            Text("このMacの接続設定とFinderの登録を削除します。NAS上のファイルはそのままです。")
          }
        }
      }
    }
    .formStyle(.grouped)
    .safeAreaInset(edge: .bottom, spacing: 0) { footer }
    .frame(width: 520, height: 760)
    .onAppear(perform: loadSettings)
    .task(id: connectionType) {
      switch connectionType {
      case .r2: await finder.refresh()
      case .smb: await smbFinder.refresh()
      case .nfs: break
      }
    }
    .onDisappear {
      secret = ""
      smbPassword = ""
      smbShares = []
    }
    .onChange(of: connectionType) { message = nil }
    .onChange(of: smbAddress) { resetShareList() }
    .onChange(of: smbUsername) { resetShareList() }
    .onChange(of: smbWorkgroup) { resetShareList() }
    .onChange(of: smbPassword) { smbShares = [] }
    .onChange(of: showSMBInFinder) { message = nil }
    .onChange(of: nfsAddress) { message = nil }
    .onChange(of: useGuest) { resetShareList() }
    // A test result only describes the values it was run with.
    .onChange(of: draft) { model.clearConnectionResult() }
    .onChange(of: secret) { model.clearConnectionResult() }
    .confirmationDialog("保存済みのシークレットを削除しますか？", isPresented: $confirmDelete) {
      Button("削除", role: .destructive) {
        Task {
          do {
            try await model.deleteSavedSecret()
            secret = ""
          } catch {
            message = Feedback(text: UploadViewModel.userMessage(for: error), succeeded: false)
          }
        }
      }
    } message: {
      Text("次のアップロードには、シークレットの再入力が必要になります。")
    }
  }

  private var destinationSettings: some View {
    Section {
      Picker("接続方式", selection: $connectionType) {
        Text("R2").tag(ConnectionType.r2)
        Text("SMB").tag(ConnectionType.smb)
        Text("NFS 4.1").tag(ConnectionType.nfs)
      }
      .pickerStyle(.segmented)
      .disabled(saving || model.isTestingConnection)

      if connectionType == .r2 {
        TextField("アカウント ID", text: $draft.accountID, prompt: Text("32文字の英数字"))
          .disabled(model.hasPendingJobs)
        TextField("バケット", text: $draft.bucket, prompt: Text("例：drive"))
          .disabled(model.hasPendingJobs)
        Picker("管轄", selection: $draft.jurisdiction) {
          Text("標準").tag(R2Configuration.Jurisdiction.standard)
          Text("EU").tag(R2Configuration.Jurisdiction.eu)
        }
        .disabled(model.hasPendingJobs)
      } else {
        if connectionType == .smb, !smbFinder.shares.isEmpty {
          Picker(
            "保存済みの共有",
            selection: Binding(get: { smbDraftID }, set: { selectSavedSMB(id: $0) })
          ) {
            Text("共有を追加…").tag(nil as String?)
            ForEach(smbFinder.shares) { share in
              Text("\(share.configuration.displayName) — \(share.configuration.host)")
                .tag(Optional(share.id))
            }
          }
          .disabled(saving)
        }
        TextField(
          "サーバーアドレス", text: networkAddress,
          prompt: Text(connectionType == .smb ? "nas.local" : "nas.local/export")
        )
        .disabled(saving)
        if connectionType == .smb {
          if !smbShares.isEmpty {
            LabeledContent("共有") {
              Menu("共有を選択…") {
                ForEach(smbShares, id: \.self) { share in
                  Button(share) { selectSMBShare(share) }
                }
              }
              .disabled(saving)
            }
          }
          Toggle("ゲストで接続", isOn: $useGuest)
            .disabled(saving)
        }
      }
    } header: {
      Text("接続先")
    } footer: {
      switch connectionType {
      case .r2:
        if model.hasPendingJobs {
          Text("未完了の転送があるため、接続先は変更できません。")
            .foregroundStyle(.secondary)
        }
      case .smb:
        Text("サーバーのアドレスだけで共有一覧を取得できます。共有名が分かる場合は、アドレスに続けて入力してください。")
      case .nfs:
        Text("サーバーに続けて共有の公開パスを入力してください。")
      }
    }
  }

  private var smbCredentials: some View {
    Section("認証情報") {
      TextField("ユーザー名", text: $smbUsername)
        .disabled(saving)
      SecureField(
        "パスワード", text: $smbPassword,
        prompt: Text(savedSMBDestination != nil ? "保存済み（変更するときだけ入力）" : "パスワード")
      )
      .disabled(saving)
      TextField("ワークグループ", text: $smbWorkgroup, prompt: Text("省略可"))
        .disabled(saving)
    }
  }

  private var smbFinderSettings: some View {
    Section {
      Toggle("Finder に表示", isOn: $showSMBInFinder)
        .disabled(saving)
      if let share = savedSMBDestination, showSMBInFinder == share.showInFinder {
        let status = smbFinder.status(for: share.id)
        LabeledContent("状態") { finderStatus(status, enabled: share.showInFinder) }
        if status.isAvailableInFinder {
          Button("Finder で開く", systemImage: "finder") {
            Task {
              do { try await smbFinder.openInFinder(id: share.id) } catch {
                message = Feedback(text: UploadViewModel.userMessage(for: error), succeeded: false)
              }
            }
          }
          .disabled(saving)
        }
      }
    } header: {
      Text("Finder")
    } footer: {
      Text("設定を保存すると共有が Finder の「場所」に表示されます。ダウンロードしたファイルはオフラインでも利用でき、変更は再接続後に同期されます。")
        .foregroundStyle(.secondary)
    }
  }

  private var editingSMB: SMBFinderDomains.Share? {
    smbFinder.shares.first { $0.id == smbDraftID }
  }

  private var savedSMBDestination: SMBFinderDomains.Share? {
    guard
      let candidate = try? SMBConfiguration(
        smbAddress, username: smbUsername, workgroup: smbWorkgroup, guest: useGuest)
    else { return nil }
    return smbFinder.shares.first { $0.id == candidate.domainID }
  }

  private var r2Credentials: some View {
    Section {
      TextField("アクセスキー ID", text: $draft.accessKeyID, prompt: Text("32文字の英数字"))
        .disabled(model.hasRunningTransfers)
      SecureField(
        "シークレット", text: $secret,
        prompt: Text(usesSavedSecret ? "保存済み（変更するときだけ入力）" : "シークレットアクセスキー")
      )
      .disabled(model.hasRunningTransfers)
      LabeledContent("接続テスト") {
        HStack(spacing: 10) {
          if let status = connectionStatus {
            Label(
              status.text,
              systemImage: status.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill"
            )
            .foregroundStyle(status.succeeded ? .green : .red)
            .lineLimit(2)
          }
          Button {
            message = nil
            Task { await model.testConnection(settings: normalizedDraft, secret: secret) }
          } label: {
            if model.isTestingConnection {
              ProgressView().controlSize(.small)
            } else {
              Text("テスト")
            }
          }
          .disabled(model.isTestingConnection || saving)
        }
      }
    } header: {
      Text("認証情報")
    } footer: {
      Text(
        "Cloudflare の R2 API トークン作成時に表示される「アクセスキー ID」と「シークレットアクセスキー」です。シークレットは Keychain に保存します。"
      )
      .foregroundStyle(.secondary)
    }
  }

  private var notificationSettings: some View {
    Section("通知") {
      LabeledContent("完了と失敗を通知") {
        Button("許可する…") {
          Task {
            let allowed = await model.enableNotifications()
            message =
              allowed
              ? Feedback(text: "通知を有効にしました。", succeeded: true)
              : Feedback(text: "通知はシステム設定の「通知」から変更できます。", succeeded: false)
          }
        }
      }
    }
  }

  private var r2FinderSettings: some View {
    Section {
      Toggle("Finder に表示", isOn: finderEnabled)
        .disabled(finder.status == .enabling)
      LabeledContent("状態") { finderStatus(finder.status, enabled: finder.isEnabled) }
      if finder.status.isAvailableInFinder {
        Button("Finder で開く", systemImage: "finder") {
          Task {
            do { try await finder.openInFinder() } catch {
              message = Feedback(text: UploadViewModel.userMessage(for: error), succeeded: false)
            }
          }
        }
      }
    } header: {
      Text("Finder")
    } footer: {
      Text("バケットを Finder のサイドバーの「場所」に表示し、Finder から開く、保存する、名前を変える、削除するといった操作ができます。")
        .foregroundStyle(.secondary)
    }
  }

  private var footer: some View {
    HStack(spacing: 12) {
      if let message {
        Label(
          message.text,
          systemImage: message.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        )
        .foregroundStyle(message.succeeded ? .green : .orange)
        .lineLimit(2)
      } else if connectionType == .r2 && model.hasRunningTransfers {
        Text("転送を一時停止すると設定を変更できます。")
          .foregroundStyle(.secondary)
      }
      Spacer()
      Button {
        save()
      } label: {
        if saving {
          ProgressView().controlSize(.small)
        } else {
          Text(saveButtonTitle)
        }
      }
      .buttonStyle(.glassProminent)
      .controlSize(.large)
      .keyboardShortcut(.defaultAction)
      .disabled(!canSave)
    }
    .font(.callout)
    .padding(.horizontal, 20)
    .padding(.bottom, 18)
    .padding(.top, 4)
  }

  private var saveButtonTitle: String {
    switch connectionType {
    case .r2: "保存"
    case .nfs: "保存して接続"
    case .smb:
      isSMBServerWithoutShare ? "共有一覧を取得" : "保存して一覧を開く"
    }
  }

  private var isSMBServerWithoutShare: Bool {
    guard let address = try? NetworkShareAddress(smbAddress, using: .smb) else { return false }
    return address.address.path(percentEncoded: false).split(separator: "/").isEmpty
  }

  private var canSave: Bool {
    guard !saving else { return false }
    if connectionType == .r2 { return !model.hasRunningTransfers && !model.isTestingConnection }
    if connectionType == .smb && !useGuest
      && smbUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return false
    }
    return !networkAddress.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var networkAddress: Binding<String> {
    connectionType == .smb ? $smbAddress : $nfsAddress
  }

  private var finderEnabled: Binding<Bool> {
    Binding(
      get: { finder.isEnabled },
      set: { enabled in Task { await finder.setEnabled(enabled) } }
    )
  }

  @ViewBuilder private func finderStatus(_ status: FinderStatus, enabled: Bool) -> some View {
    switch status {
    case .off:
      Text(enabled ? "接続設定を保存すると表示します" : "表示していません")
        .foregroundStyle(.secondary)
    case .enabling:
      HStack(spacing: 6) {
        ProgressView().controlSize(.small)
        Text("準備中…").foregroundStyle(.secondary)
      }
    case .on(userEnabled: true):
      Label("Finder の「場所」に表示されています", systemImage: "checkmark.circle.fill")
        .foregroundStyle(.green)
    case .on(userEnabled: false):
      Label("システム設定で R2 Mountain の拡張機能をオンにしてください", systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
        .lineLimit(2)
    case .failed(let text):
      Label(text, systemImage: "xmark.octagon.fill")
        .foregroundStyle(.red)
        .lineLimit(3)
    }
  }

  private var usesSavedSecret: Bool {
    model.hasSavedSecret && draft.accountID == model.settings.accountID
      && draft.accessKeyID == model.settings.accessKeyID
  }

  private var connectionStatus: Feedback? {
    guard let text = model.connectionMessage, !model.isTestingConnection else { return nil }
    return Feedback(text: text, succeeded: model.connectionSucceeded)
  }

  private var normalizedDraft: SavedR2Settings {
    var result = draft
    result.accountID = result.accountID.trimmingCharacters(in: .whitespacesAndNewlines)
    result.accessKeyID = result.accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
    result.bucket = result.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
    return result
  }

  private func loadSettings() {
    guard !saving else { return }
    smbShares = []
    connectionType = savedType
    draft = model.settings
    secret = ""
    let legacy = try? NetworkShareAddress(legacyNetworkAddress)
    let selectedID = ApplicationWindows.shared.selectedSMBShareID
    let share = smbFinder.shares.first { $0.id == selectedID } ?? smbFinder.shares.first
    selectSavedSMB(id: share?.id)
    if share == nil {
      smbAddress =
        legacySMBAddress.isEmpty && legacy?.shareProtocol == .smb
        ? legacyNetworkAddress : legacySMBAddress
      useGuest = legacySMBGuest
    }
    nfsAddress =
      savedNFSAddress.isEmpty && legacy?.shareProtocol == .nfs
      ? legacyNetworkAddress : savedNFSAddress
  }

  private func selectSavedSMB(id: String?) {
    let share = smbFinder.shares.first { $0.id == id }
    let configuration = share?.configuration
    smbDraftID = share?.id
    smbAddress = configuration?.address.absoluteString ?? ""
    smbUsername = configuration?.username ?? ""
    smbWorkgroup = configuration?.workgroup ?? ""
    smbPassword = ""
    useGuest = configuration?.guest ?? false
    showSMBInFinder = share?.showInFinder ?? true
    resetShareList()
  }

  private func removeSMB(id: String) {
    saving = true
    Task {
      defer { saving = false }
      do {
        try await smbFinder.remove(id: id)
        selectSavedSMB(id: smbFinder.shares.first?.id)
      } catch {
        message = Feedback(text: UploadViewModel.userMessage(for: error), succeeded: false)
      }
    }
  }

  private func resetShareList() {
    smbShares = []
    message = nil
  }

  private func selectSMBShare(_ share: String) {
    do {
      let server = try NetworkShareAddress(smbAddress, using: .smb)
      smbAddress = try SMBConfiguration.address(on: server, selectingShare: share).absoluteString
    } catch {
      message = Feedback(text: error.localizedDescription, succeeded: false)
    }
  }

  private func save() {
    guard canSave else { return }
    let selectedType = connectionType
    let r2Draft = normalizedDraft
    let r2Secret = secret
    let smb = (
      address: smbAddress, username: smbUsername, workgroup: smbWorkgroup,
      guest: useGuest, password: smbPassword, showInFinder: showSMBInFinder, previousID: smbDraftID
    )
    let nfs = nfsAddress
    saving = true
    message = nil
    Task {
      defer { saving = false }
      do {
        switch selectedType {
        case .r2:
          try await model.saveSettings(r2Draft, secret: r2Secret)
          secret = ""
          draft = model.settings
          savedType = .r2
          ApplicationWindows.shared.destination = .r2
          message = Feedback(text: "保存しました。", succeeded: true)
        case .smb:
          let endpoint = try NetworkShareAddress(smb.address, using: .smb)
          if endpoint.address.path(percentEncoded: false).split(separator: "/").isEmpty {
            let shares = try await SMBMountClient.availableShares(
              on: endpoint, username: smb.username, workgroup: smb.workgroup,
              password: smb.password, guest: smb.guest)
            if smbPassword == smb.password && smbAddress == smb.address { smbShares = shares }
            return
          }
          let candidate = try SMBConfiguration(
            smb.address, username: smb.username, workgroup: smb.workgroup, guest: smb.guest)
          try await smbFinder.save(
            candidate, password: smb.password, showInFinder: smb.showInFinder,
            replacing: smb.previousID)
          smbPassword = ""
          smbDraftID = candidate.domainID
          savedType = .smb
          message = Feedback(text: "SMB の接続設定を保存しました。", succeeded: true)
          ApplicationWindows.shared.showMain(destination: .smb(candidate.domainID))
        case .nfs:
          try await saveNFS(nfs)
        }
      } catch is CancellationError {
        // macOS authentication or share selection was dismissed.
      } catch {
        message = Feedback(text: UploadViewModel.userMessage(for: error), succeeded: false)
      }
    }
  }

  private func saveNFS(_ address: String) async throws {
    let share = try NetworkShareAddress(address, using: .nfs)
    let mountPoint = try await NetworkShareMount.mount(share)
    savedNFSAddress = share.address.absoluteString
    savedType = .nfs
    let opened = NSWorkspace.shared.open(mountPoint)
    message = Feedback(
      text: opened ? "共有を Finder で開きました。" : "共有に接続しました。Finder の「場所」から開いてください。",
      succeeded: true)
  }
}
