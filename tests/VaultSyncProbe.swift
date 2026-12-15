import Foundation

@main struct VaultSyncProbe {
  static func main() async throws {
    let args = CommandLine.arguments
    let pair = try SyncPair(code: readLine() ?? "")
    let root = URL(fileURLWithPath: args[1])
    let engine = try VaultSync(
      root: root.appending(path: "Vault"), scope: "", pair: pair,
      storage: root.appending(path: "State"))
    let preview = try await engine.preview()
    print("versions", preview.history.count, "changes", preview.plan.changes.count)
    if args[2] == "sync" { try await engine.apply(preview.plan) }
  }
}
