import Foundation

@main struct VaultSyncProbe {
  static func main() async throws {
    let args = CommandLine.arguments
    let pair = try SyncPair(code: readLine() ?? "")
    let root = URL(fileURLWithPath: args[1])
    if args[2] == "reject-root" {
      do {
        _ = try VaultSync(
          root: root.appending(path: "Vault"), scope: "", pair: pair,
          storage: root.appending(path: "State"))
        fatalError("Invitation accepted an entire vault")
      } catch is VaultIssue { return }
    }
    let action = args[2]
    if action == "claim" {
      let claimed = try await pair.claim()
      print(try JSONEncoder().encode(claimed).base64EncodedString())
      return
    }
    if action == "used" {
      do {
        _ = try await pair.claim()
        fatalError("Ticket reused")
      } catch SyncFault.http(403) { return }
    }
    if ["invite", "role", "revoke"].contains(action) {
      let report = try await pair.membership()
      if action == "invite" {
        print(try await pair.invite(report, label: args[3], role: args[4]))
      } else {
        let member = report.members.first { $0.label == args[3] }!
        if action == "role" {
          try await pair.changeRole(report, id: member.id, role: args[4])
        } else {
          try await pair.revoke(report, id: member.id)
        }
      }
      return
    }
    if action == "revoked" {
      do {
        _ = try await pair.membership()
        fatalError("Revoked member could still read")
      } catch SyncFault.http(403) { return }
    }
    let engine = try await VaultSync.connect(
      root: root.appending(path: "Vault"), scope: args.count > 3 ? args[3] : "", pair: pair,
      storage: root.appending(path: "State"))
    let preview = try await engine.preview()
    if args[2] == "downgrade" {
      precondition(preview.access == .editor && preview.plan.uploads)
      FileHandle.standardOutput.write(Data("ready\n".utf8))
      precondition(readLine() == "apply")
      do {
        try await engine.apply(preview.plan)
        fatalError("Demoted editor uploaded")
      } catch SyncFault.http(403) {}
      let pending = await engine.hasPendingWork
      let after = try await engine.preview()
      precondition(!pending && after.queued == 0 && after.access == .viewer && !after.canApply)
      return
    }
    if let access = preview.access { print(access.rawValue, preview.canApply) }
    print("versions", preview.history.count, "changes", preview.plan.changes.count)
    if args[2] == "sync" { try await engine.apply(preview.plan) }
  }
}
