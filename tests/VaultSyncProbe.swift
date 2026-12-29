import CryptoKit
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
    if action == "blocked-scan" {
      let folder = try SyncFolder(root: root.appending(path: "Vault"), folder: "")
      do {
        _ = try folder.scan()
        fatalError("Accepted an unavailable file")
      } catch NoteError.unavailable { return }
    }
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
    if action == "poll-edit" {
      let url = root.appending(path: "Vault/Attachment.bin")
      let fm = FileManager.default
      let stamp = try fm.attributesOfItem(atPath: url.path)[.modificationDate] as! Date
      for _ in 0..<2 {
        let idle = try await engine.preview(automatic: true)
        precondition(idle.plan.changes.isEmpty)
      }
      var bytes = try Data(contentsOf: url)
      bytes[bytes.count - 1] ^= 1
      try bytes.write(to: url)
      try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
      let edit = try await engine.preview(automatic: true)
      precondition(edit.plan.uploads && edit.plan.changes.count == 1)
      try await engine.apply(edit.plan)
      let next = try await engine.preview(automatic: true)
      precondition(next.plan.changes.isEmpty && next.plan.parent == edit.plan.target)
      return
    }
    if action == "retire" || action == "socket-watch" {
      guard let (version, file, state) = try await engine.liveBase(path: "Plan.md") else {
        fatalError("Missing installed baseline")
      }
      let live = try await LiveSync(
        pair: pair, report: pair.membership(), version: version,
        file: file, state: state, name: "Retirement probe")
      try await live.pull()
      if action == "socket-watch" {
        precondition(live.streaming)
        FileHandle.standardOutput.write(Data("ready\n".utf8))
        precondition(readLine() == "check")
        do {
          try await live.pull()
          fatalError("Revoked socket could still read")
        } catch SyncFault.http(403) { return }
      }
      let (text, _) = try live.reconcile(
        "preserved live", selection: NSRange(location: 0, length: 0))
      try await live.publish(caret: 0)
      try Data(text.utf8).write(to: root.appending(path: "Vault/" + args[3] + "/Plan.md"))
      let plan = try await engine.preview().plan
      try await engine.apply(plan)
      guard let snapshot = await engine.operation(for: plan.target) else {
        fatalError("Missing snapshot operation")
      }
      try await live.retireIfCovered(by: plan, share: pair.share, snapshot: snapshot)
      return
    }
    if action == "checkpoint" {
      let ids = try await engine.checkpoint()
      print(ids.base, ids.snapshot)
      return
    }
    if action == "live" {
      let editor = try SyncPair(code: readLine() ?? "")
      let viewer = try SyncPair(code: readLine() ?? "")
      guard let (version, file, state) = try await engine.liveBase(path: "Plan.md") else {
        fatalError("Missing installed baseline")
      }
      @MainActor func join(_ device: SyncPair, _ name: String) async throws -> LiveSync {
        let folder = state.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try await LiveSync(
          pair: device, report: device.membership(), version: version,
          file: file, state: folder, name: name)
      }
      let a = try await join(pair, "Alice")
      let b = try await join(editor, "Bob")
      let c = try await join(viewer, "Carol")
      let end = NSRange(location: 9, length: 0)
      try await a.pull()
      try await b.pull()
      _ = try a.reconcile("🪨original", selection: end)
      _ = try b.reconcile("original!", selection: end)
      precondition(a.streaming && b.streaming, "WebSocket transport unavailable")
      try await a.publish(caret: 2, length: 4)
      do {
        try await b.publish(caret: 9)
        fatalError("Race went undetected")
      } catch SyncFault.http(412) {}
      try await b.pull()
      let (combined, caret) = try b.reconcile("original!", selection: end)
      precondition(combined == "🪨original!" && caret.location == 11)
      precondition(b.cursors().first?.name == "Alice" && b.cursors().first?.offset == 2)
      precondition(b.cursors().first?.length == 4)
      try await b.publish(caret: 11)
      try await a.pull()
      let (settled, _) = try a.reconcile("🪨original", selection: end)
      precondition(settled == combined && a.cursors().first?.offset == 11)
      try await c.pull()
      let (observed, _) = try c.reconcile("original", selection: end)
      precondition(c.viewer && observed == combined && c.cursors().count == 2)
      try await c.publish(caret: 0)
      let reopened = try await join(editor, "Bob")
      try await reopened.pull()
      let (again, _) = try reopened.reconcile(combined, selection: end)
      precondition(again == combined && reopened.cursors().count == 2)
      print("Live collaboration passed")
      return
    }
    if ["continuous", "compact", "trash", "move"].contains(action) {
      if action == "compact" {
        guard let (version, file, state) = try await engine.liveBase(path: "Plan.md"),
          file.document != nil else { fatalError("No persisted document") }
        let report = try await pair.membership()
        let writer = try LiveSync(pair: pair, report: report, version: version, file: file,
          state: state, name: "Writer")
        try await writer.pull()
        precondition(writer.streaming)
        var text = String(decoding: file.bytes, as: UTF8.self)
        _ = try writer.reconcile(text, selection: NSRange())
        for _ in 0..<132 {
          text.append("x")
          _ = try writer.reconcile(text, selection: NSRange())
          try await writer.publish(caret: 0)
          precondition(writer.streaming, "Unexpected HTTP fallback")
        }
        let fresh = state.appending(path: "cold")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        let late = try LiveSync(pair: pair, report: report, version: version, file: file,
          state: fresh, name: "Late")
        try await late.pull()
        let (joined, _) = try late.reconcile(String(decoding: file.bytes, as: UTF8.self),
          selection: NSRange())
        precondition(joined == text)
        // A peer publishes the live text while this writer keeps typing offline.
        let secret = try pair.keys(report).last!
        let history = LiveHistory(share: pair.share, key: SymmetricKey(data: secret),
          state: state, version: version)
        let published = try history.combine(old: file, remote: file, path: file.path,
          local: Data(text.utf8))!
        let offline = Data((text + " offline").utf8)
        let resumed = try history.combine(old: file, remote: published, path: file.path,
          local: offline)
        precondition(resumed?.bytes == offline, "Duplicated live edits after disconnect")
        try Data(text.utf8).write(to: root.appending(path: "Vault/" + args[3] + "/Plan.md"))
      }
      if action == "move" || action == "trash" {
        let path = action == "move" ? "Plan.md" : "Renamed.md"
        guard let (_, _, state) = try await engine.liveBase(path: path) else { fatalError("No base") }
        let folder = root.appending(path: "Vault/" + args[3])
        if action == "move" {
          try FileManager.default.moveItem(at: folder.appending(path: path), to: folder.appending(path: "Renamed.md"))
          try SyncFileAction.record(in: state, from: path, to: "Renamed.md")
        } else {
          try VaultDisk(root: folder).trash(path)
          try SyncFileAction.record(in: state, from: path, to: nil)
        }
      }
      let auto = try await engine.preview(coedit: true, automatic: true)
      precondition(auto.liveSafe, "Unsafe automatic plan: \(auto.plan.warnings)")
      try await engine.apply(auto.plan)
      return
    }
    guard ["sync", "preview", "stale-download", "interrupt-upload", "interrupt-baseline",
           "interrupt-download", "downgrade"].contains(action) else {
      fatalError("Unknown vault probe action: \(action)")
    }
    let preview = try await engine.preview()
    if action == "stale-download" {
      precondition(!preview.plan.uploads && preview.plan.local != preview.plan.output)
      let note = root.appending(path: "Vault/Note.md")
      let original = try Data(contentsOf: note)
      try Data("racing edit".utf8).write(to: note)
      do {
        try await engine.apply(preview.plan)
        fatalError("Overwrote a concurrent edit")
      } catch NoteError.changed {}
      let pending = await engine.hasPendingWork
      let saved = try Data(contentsOf: note)
      precondition(!pending && saved == Data("racing edit".utf8))
      try original.write(to: note)
      let outcome = try await engine.apply(preview.plan, canInstallAutomatically: { false })
      let deferred = await engine.hasPendingWork
      precondition(outcome == .deferred && !deferred)
      return
    }
    if ["interrupt-upload", "interrupt-baseline", "interrupt-download"].contains(action) {
      // Fail the final baseline write after publication or installation.
      precondition(preview.plan.uploads == (action == "interrupt-upload"))
      precondition((preview.plan.local != preview.plan.output) == (action == "interrupt-download"))
      let state = try SyncFileAction.directory(
        root: root.appending(path: "Vault"), scope: "", pair: pair, storage: root.appending(path: "State")
      ).appending(path: pair.share)
      let marker = state.appending(path: "applied.json")
      let prior = try? Data(contentsOf: marker)
      if prior != nil { try FileManager.default.removeItem(at: marker) }
      try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
      defer {
        try? FileManager.default.removeItem(at: marker)
        try? prior?.write(to: marker)
      }
      do {
        try await engine.apply(preview.plan)
        fatalError("Unexpectedly replaced baseline directory")
      } catch is CocoaError {
        let operation = await engine.operation(for: preview.plan.target)
        precondition(operation != nil)
      }
      return
    }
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
    for (old, new) in preview.moves {
      print("move", old, "->", new)
      if let id = preview.plan.localIDs?[old],
        preview.plan.result.contains(where: { $0.fileID == id && $0.path == new }) {
        print("verified rename", old, "->", new)
      }
    }
    print("versions", preview.history.count, "changes", preview.plan.changes.count)
    if args[2] == "sync" { try await engine.apply(preview.plan) }
  }
}
