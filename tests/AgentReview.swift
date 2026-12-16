import Foundation

/// Exercise the real CLI and the same local review code as the Mac sheet.
@main @MainActor struct AgentReview {
  static func denied(_ operation: () throws -> Void) {
    do {
      try operation()
      fatalError("Unexpected success")
    } catch {}
  }

  static func main() throws {
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: temp) }
    let disk = VaultDisk(
      root: temp.appending(path: "Vault"), recoveryRoot: temp.appending(path: "Recovery"))
    try fm.createDirectory(at: disk.root, withIntermediateDirectories: true)
    let store = AgentStore(disk: disk)
    let path = "Research/Crête.md"
    let before = Data("First\r\n".utf8)
    try disk.create(path, data: before)
    let file = try disk.file(path)
    let grant = try store.grant(name: "Hermes", folder: "Research", create: true, append: true)
    func cli(_ args: String...) throws -> [String: Any] {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
      process.arguments =
        [
          "--vault", try store.scope(grant.folder).path, "--grant", store.directory(grant).path,
          "--json",
        ] + args
      let output = Pipe()
      process.standardOutput = output
      try process.run()
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { throw VaultIssue("CLI failed") }
      return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }
    func request(_ receipt: [String: Any]) throws -> AgentEntry {
      var warnings: [String] = []
      let active = try store.grants(warnings: &warnings).first!
      return try store.history(active, warnings: &warnings).first {
        $0.request.id == receipt["id"] as? String
      }!
    }
    func check(_ condition: Bool) { precondition(condition) }
    let revision = try cli("read", "Crête.md")["revision"] as! String
    let receipt = try cli("propose-append", "Crête.md", revision, "🌲\n")
    let pending = try request(receipt)
    try check(file.read() == before)
    let queued = store.directory(grant).appending(path: pending.request.id + ".request")
    let saved = try Data(contentsOf: queued)
    try (saved + Data(" ".utf8)).write(to: queued, options: .atomic)
    denied { try store.decide(pending, .approve) }
    var forged = pending.request
    forged.status = .applied
    forged.resultHash = revision
    try JSONEncoder().encode(forged).write(to: queued, options: .atomic)
    var issues: [String] = []
    try check(store.history(grant, warnings: &issues).isEmpty)
    check(issues.count == 1)
    denied { try store.decide(pending, .undo) }
    try saved.write(to: queued, options: .atomic)
    try disk.checkpoint("unsaved", path: path, original: before)
    denied { try store.decide(pending, .approve) }
    try disk.clear(path)
    try file.replace(Data("external".utf8), expecting: before)
    denied { try store.decide(pending, .approve) }
    try file.replace(before, expecting: Data("external".utf8))
    try store.decide(pending, .approve)
    denied { try store.decide(pending, .approve) }
    let after = before + Data("🌲\n".utf8)
    try check(file.read() == after)
    let approved = try request(receipt)
    // Both files can survive a crash between committing and retiring the proposal.
    try saved.write(to: queued)
    issues = []
    let duplicates = try store.history(grant, warnings: &issues)
    check(duplicates.count == 1 && duplicates.first?.request.phase == .applied)
    check(issues.contains { $0.contains("remain in the inbox") })
    denied { try store.decide(pending, .approve) }
    let decisions = store.decisions(grant)
    let backup = temp.appending(path: "DecisionBackup")
    try fm.moveItem(at: decisions, to: backup)
    try Data().write(to: decisions)
    issues = []
    try check(store.history(grant, warnings: &issues).count == 1)
    check(issues.contains { $0.contains("decision history") })
    denied { try store.decide(pending, .approve) }
    try fm.removeItem(at: decisions)
    try fm.moveItem(at: backup, to: decisions)
    try fm.removeItem(at: queued)
    try file.replace(before, expecting: after)
    denied { try store.decide(approved, .undo) }
    try file.replace(after, expecting: before)
    // Simulate a crash after installing the note and before committing the final status.
    let journal = store.decisions(grant).appending(path: approved.request.id + ".request")
    var interrupted = approved.request
    interrupted.status = .applying
    try JSONEncoder().encode(interrupted).write(to: journal, options: .atomic)
    try store.decide(request(receipt), .reconcile)
    try check(request(receipt).request.phase == .applied)
    try store.decide(request(receipt), .undo)
    try check(file.read() == before)
    try check(request(receipt).request.phase == .undone)
    let create = try cli("propose-create", "New.md", "new note")
    let collision = try cli("propose-create", "New.md", "conflict")
    try store.decide(request(create), .approve)
    denied { try store.decide(request(collision), .approve) }
    try store.decide(request(collision), .reject)
    try check(request(collision).request.phase == .rejected)
    let last = try cli("propose-create", "Denied.md", "denied")
    let folder = store.directory(grant)
    try fm.createDirectory(
      at: folder.deletingLastPathComponent().appending(path: UUID().uuidString),
      withIntermediateDirectories: false)
    try Data("invalid".utf8).write(to: folder.appending(path: "broken.request"))
    var warnings: [String] = []
    try check(store.grants(warnings: &warnings) == [grant])
    try check(store.history(grant, warnings: &warnings).count == 4)
    check(warnings.count == 2)
    // An inbox copy of the old grant must never authorize the CLI or the app.
    try JSONEncoder().encode(grant).write(to: folder.appending(path: "grant.json"))
    try store.revoke(grant)
    denied { _ = try cli("read", "Crête.md") }
    denied { try store.decide(request(last), .approve) }
    try fm.removeItem(at: folder)
    issues = []
    let revoked = try store.grants(warnings: &issues).first!
    check(!revoked.active)
    let surviving = try store.history(revoked, warnings: &issues)
    check(surviving.count == 3 && issues.contains { $0.contains("proposal inbox") })
    try store.decide(request(create), .undo)
    try check(disk.trashed().contains { $0.path == "Research/New.md" })
    // Approval follows the CLI's name rule and review escapes paths that break it.
    func proposed(_ path: String) -> AgentRequest {
      AgentRequest(id: "", operation: .create, path: path, text: "x", revision: nil)
    }
    for path in ["Plain.md", "Folder/👨\u{200D}👩\u{200D}👧.md", "می\u{200C}خواهم.md"] {
      check(proposed(path).plainPath && proposed(path).shownPath == path)
    }
    for path in [
      "Invoice\u{202E}dm.exe.md", "Zero\u{200B}.md", "Tail\u{200D}.md", "\u{200C}.trash/a.md",
      " Lead.md", "Folder /a.md", "Soft\u{00AD}.md",
    ] {
      check(!proposed(path).plainPath)
    }
    check(proposed("Invoice\u{202E}dm.exe.md").shownPath == "Invoice\\u{202E}dm.exe.md")
    check(proposed("Folder /a.md").shownPath == "Folder\\u{20}/a.md")
    print(
      "Verified Mac grants, CLI proposals, draft and revision conflicts, recovery, revocation, undo and Trash"
    )
  }
}
