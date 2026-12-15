import CryptoKit
import Foundation

@main struct PrivateSyncProbe {
  static func main() async throws {
    let env = ProcessInfo.processInfo.environment
    let args = CommandLine.arguments
    let client = try PrivateSync(
      root: URL(fileURLWithPath: args[1]), port: UInt16(args[2])!,
      share: env["TEST_SHARE"]!, token: env["TEST_TOKEN"]!,
      key: SymmetricKey(data: Data(base64Encoded: env["TEST_KEY"]!)!))
    let note = UUID(uuidString: "847107C3-249A-448B-B859-7EF61CD76151")!
    let revisions = [
      SyncRevision(fileID: note, path: "Field journal.md", bytes: Data("Secret trail 🌲\r\n".utf8)),
      SyncRevision(
        fileID: UUID(uuidString: "01C1417B-42BB-4825-BBB5-D02D28C545CD")!,
        path: "Flag.png",
        bytes: try Data(contentsOf: URL(fileURLWithPath: "tests/fixtures/Vault/Flag.png"))),
      SyncRevision(
        fileID: note, path: "North/Renamed.md", bytes: Data("Secret trail 🌲\n![[Flag.png]]".utf8)),
    ]
    switch args[3] {
    case "queue":
      for revision in revisions { try await client.enqueue(revision) }
      let pending = await client.pending
      precondition(pending == 3)
    case "push":
      try await client.push()
      let pending = await client.pending
      precondition(pending == 0)
    case "denied":
      do {
        try await client.push()
        fatalError("Viewer write accepted")
      } catch SyncFault.http(403) {}
      let pending = await client.pending
      precondition(pending == 3)
    case "reject":
      do {
        _ = try await client.pullOne()
        fatalError("Unauthenticated data accepted")
      } catch CryptoKitError.authenticationFailure {}
      let received = await client.received
      precondition(received == 0)
    case "stalePush":
      do {
        try await client.push()
        fatalError("Wrote into rolled-back history")
      } catch SyncFault.historyChanged {}
      let pending = await client.pending
      precondition(pending == 3)
    case "stale":
      do {
        _ = try await client.pullOne()
        fatalError("Lost history")
      } catch SyncFault.historyChanged {}
    case "pull":
      while try await client.pullOne() != nil {}
      let received = await client.received
      precondition(received == revisions.count)
      for (index, expected) in revisions.enumerated() {
        let stored = try await client.revision(at: index + 1)
        precondition(stored == expected)
      }
    default: fatalError("Unknown test")
    }
  }
}
