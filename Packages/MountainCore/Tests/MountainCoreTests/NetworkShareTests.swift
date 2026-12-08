import Foundation
import Testing

@testable import MountainCore

@Suite struct NetworkShareTests {
  @Test func acceptsSMBServersAndShares() throws {
    let server = try NetworkShareAddress("smb://nas.local")
    #expect(server.shareProtocol == .smb)
    #expect(server.mountURL == server.address)

    let share = try NetworkShareAddress("  SMB://nas.local:1445/撮影 素材  ")
    #expect(share.address.scheme == "smb")
    #expect(share.address.port == 1445)
    #expect(share.address.path == "/撮影 素材")
    #expect(share.mountURL == share.address)
  }

  @Test func pinsNFS41AndPreservesExplicitPort() throws {
    let export = try NetworkShareAddress("nfs://[fd00::42]:20491/exports/media")
    #expect(export.shareProtocol == .nfs)
    #expect(export.address.query == nil)
    #expect(export.mountURL.path == "/exports/media")
    #expect(export.mountURL.query == "options=vers:4.1,retrycnt:0,port:20491")

    let root = try NetworkShareAddress("nfs://nas.local")
    #expect(root.mountURL.path == "/")
    #expect(root.mountURL.query == "options=vers:4.1,retrycnt:0")
  }

  @Test func rejectsCredentialsAndUserSuppliedOptions() {
    #expect(throws: NetworkShareAddress.AddressError.credentialsInAddress) {
      try NetworkShareAddress("smb://user:password@nas.local/share")
    }
    #expect(throws: NetworkShareAddress.AddressError.optionsInAddress) {
      try NetworkShareAddress("nfs://nas.local/share?options=vers:3")
    }
    #expect(throws: NetworkShareAddress.AddressError.optionsInAddress) {
      try NetworkShareAddress("smb://nas.local/share#fragment")
    }
  }

  @Test func theSelectedProtocolCompletesAnAddressWithoutAScheme() throws {
    let smb = try NetworkShareAddress(" nas.local:1445/share ", using: .smb)
    #expect(smb.address.absoluteString == "smb://nas.local:1445/share")
    let nfs = try NetworkShareAddress("nas.local/export", using: .nfs)
    #expect(nfs.address.absoluteString == "nfs://nas.local/export")
    #expect(nfs.mountURL.query == "options=vers:4.1,retrycnt:0")
    #expect(throws: NetworkShareAddress.AddressError.protocolMismatch) {
      try NetworkShareAddress("smb://nas.local/share", using: .nfs)
    }
  }

  @Test(arguments: [
    "file:///tmp/test", "smb:///share", "smb://nas.local:65536/share", "nfs://nas.local/a%2500b",
  ])
  func rejectsInvalidAddresses(_ address: String) {
    #expect(throws: NetworkShareAddress.AddressError.invalidAddress) {
      try NetworkShareAddress(address)
    }
  }

  @Test func readsNegotiatedNFSVersionInsteadOfRequestedVersion() {
    let json = """
      {
        "nas.local:/export": {
          "Mount Point": "/Volumes/export",
          "Current mount parameters": {"NFS parameters": ["vers=4.0", "tcp", "port=20491"]},
          "Original mount options": {"NFS parameters": ["vers=4.1", "tcp", "port=20490"]}
        }
      }
      """
    let parameters = NFSMountParameters(report: Data(json.utf8))
    #expect(parameters?.version == "4.0")
    #expect(parameters?.port == 20491)
    #expect(parameters?.mountPoint == "/Volumes/export")
    let standard = json.replacingOccurrences(of: "vers=4.0", with: "vers=4.1")
      .replacingOccurrences(of: #", "port=20491""#, with: "")
    let standardParameters = NFSMountParameters(report: Data(standard.utf8))
    #expect(standardParameters?.version == "4.1")
    #expect(standardParameters?.port == 2049)
    #expect(NFSMountParameters(report: Data("{}".utf8)) == nil)
    #expect(NFSMountParameters(report: Data(json.utf8), sourceName: "other.nas:/export") == nil)
  }
}
