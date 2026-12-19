import Foundation
import Testing

@testable import MountainCore

@Suite struct SMBConfigurationTests {
  @Test func selectingAShareBuildsASafeURLAndKeepsThePort() throws {
    let server = try NetworkShareAddress("nas.local:1445", using: .smb)
    let address = try SMBConfiguration.address(on: server, selectingShare: "Space # Share")
    #expect(address.absoluteString == "smb://nas.local:1445/Space%20%23%20Share")
    let chosen = try SMBConfiguration(address.absoluteString, username: "user")
    #expect(chosen.share == "Space # Share")
    #expect(chosen.port == 1445)
    #expect(throws: MountError.invalidName) {
      try SMBConfiguration.address(on: server, selectingShare: "../other")
    }
    #expect(throws: NetworkShareAddress.AddressError.protocolMismatch) {
      try SMBConfiguration.address(
        on: NetworkShareAddress("nfs://nas.local"), selectingShare: "share")
    }
  }

  @Test func canonicalDomainIsScopedToTheShareAndAccount() throws {
    let first = try SMBConfiguration("smb://NAS.local:1445/team/shared", username: "alice")
    let sameHost = try SMBConfiguration("nas.local:1445/team/shared", username: "alice")
    let differentShare = try SMBConfiguration("nas.local:1445/archive/shared", username: "alice")
    let differentUser = try SMBConfiguration("nas.local:1445/team/shared", username: "bob")

    #expect(first.port == 1445)
    #expect(first.share == "team")
    #expect(first.rootPath == "shared")
    #expect(first.domainID == sameHost.domainID)
    #expect(first.domainID != differentShare.domainID)
    #expect(first.domainID != differentUser.domainID)
    #expect(SMBConfiguration.isSMBDomain(first.domainID))
    #expect(!SMBConfiguration.isSMBDomain("smb.backup"))
  }

  @Test func requiresAShareAndValidatesNames() {
    #expect(throws: SMBError.shareRequired) {
      try SMBConfiguration("smb://nas.local", username: "alice")
    }
    #expect(throws: SMBError.credentialsRequired) {
      try SMBConfiguration("smb://nas.local/public", username: "")
    }
    #expect(throws: MountError.invalidName) {
      try SMBConfiguration("smb://nas.local/public/%5Csecret", username: "alice")
    }
    #expect(throws: MountError.invalidName) {
      try SMBConfiguration("smb://nas.local/public/%2E%2E", username: "alice")
    }
  }

  @Test func cachedListingsKeepTheirServerVersions() async throws {
    let items = try ItemStore(url: nil, bucket: "Share")
    let root = ItemRecord.rootID
    #expect(await items.cachedChildren(of: root) == nil)
    let original = RemoteEntry(
      key: "report.txt", name: "report.txt", kind: .file, size: 10, lastModified: nil,
      eTag: "first")
    let replacement = RemoteEntry(
      key: "report.txt", name: "report.txt", kind: .file, size: 10, lastModified: nil,
      eTag: "replacement")
    let first = try await items.reconcile(
      folderID: root, folderKey: "", entries: [original], listedAfter: .max)
    let changed = try await items.reconcile(
      folderID: root, folderKey: "", entries: [replacement], listedAfter: .max)
    #expect(first.first?.id == changed.first?.id)
    #expect(await items.cachedChildren(of: root)?.first?.eTag == "replacement")

    _ = try await items.reconcile(folderID: root, folderKey: "", entries: [], listedAfter: .max)
    #expect(await items.cachedChildren(of: root) == [])
  }
}
