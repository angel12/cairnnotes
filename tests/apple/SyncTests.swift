import CryptoKit
import SwiftUI
import XCTest

@testable import Cairn

final class SyncTests: XCTestCase {
  @MainActor func testDisconnectKeepsOtherFolderWarnings() {
    let library = Library()
    library.automaticSyncWarnings = ["A": "A · unavailable", "B": "Review changes · B"]
    library.clearSyncWarning(for: "C")
    XCTAssertTrue(library.syncNeedsAttention)
    XCTAssertEqual(library.syncMessage, "A · unavailable · Review changes · B")
    library.clearSyncWarning(for: "B", fallback: "Sync completed")
    XCTAssertEqual(library.syncMessage, "A · unavailable")
    library.clearSyncWarning(for: "A")
    XCTAssertFalse(library.syncNeedsAttention)
    XCTAssertNil(library.syncMessage)
  }

  func testVaultSync() async throws {
    let config = (ProcessInfo.processInfo.environment["CAIRN_TEST_PAIR"] ?? "").components(
      separatedBy: ":")
    guard config.count >= 6 else { throw XCTSkip("Use scripts/roundtrip.sh") }
    let pair = SyncPair(
      server: URL(string: "http://127.0.0.1:" + config[0])!,
      share: config[4], token: config[5], key: Data(SHA256.hash(data: Data(config[3].utf8))))
    let code = try JSONEncoder().encode(pair).base64EncodedString()
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let a = root.appending(path: "a")
    let b = root.appending(path: "b")
    let scope = a.appending(path: "Share")
    try fm.createDirectory(at: scope, withIntermediateDirectories: true)
    try fm.createDirectory(at: b, withIntermediateDirectories: true)
    let note = scope.appending(path: "Trail.md")
    let original = Data("🌲 lake at sunrise\r\n![[../outside.png]]".utf8)
    try original.write(to: note)
    try Data([1]).write(to: a.appending(path: "outside.png"))
    try Data([2]).write(to: scope.appending(path: ".private"))
    let blob = Data(repeating: 255, count: 1_200_001) + Data([53])
    try blob.write(to: scope.appending(path: "Photo.png"))
    let ink = try exampleInk()
    try ink.write(to: scope.appending(path: "Diagram.cairnink"))
    // Use distinct chunks so deduplication cannot reduce the upload to one record.
    var maximum = ink
    while maximum.count < InkDocument.byteLimit {
      let count = min(384 * 1024, InkDocument.byteLimit - maximum.count)
      let start = maximum.count
      maximum.append(Data(repeating: 32, count: count))
      maximum[start + start / (384 * 1024)] = 10
    }
    _ = try inspectInk(data: maximum)
    let large = "Maximum.cairnink"
    try maximum.write(to: scope.appending(path: large))
    try Data("[[Diagram.cairnink#^diagram|view]]".utf8).write(
      to: scope.appending(path: "Summary.md"))
    let one = try VaultSync(
      root: a, scope: "Share", pair: pair, storage: root.appending(path: "sa"))
    let two = try VaultSync(
      root: b, scope: "", pair: SyncPair(code: code), storage: root.appending(path: "sb"))
    if config[1] == "restore" {
      let clean = try await two.preview()
      XCTAssertGreaterThan(clean.history.count, 4)
      XCTAssertEqual(clean.access, .viewer)
      XCTAssertTrue(clean.canApply)
      XCTAssertFalse(clean.plan.uploads)
      try await two.apply(clean.plan)
      let base = try await two.liveBase(path: "Trail.md")
      let (version, file, state) = try XCTUnwrap(base)
      let viewer = try await LiveSync(pair: pair, privateAccess: two.liveAccess,
        version: version, file: file, state: state, name: "Reader")
      let readOnly = await viewer.viewer
      XCTAssertTrue(readOnly)
      try await viewer.pull()
      try await viewer.publish(caret: 0)
      do {
        _ = try await viewer.reconcile("Local viewer edit", selection: NSRange())
        XCTFail("A viewer reconciled a local edit into the shared document")
      } catch NoteError.changed {}
      XCTAssertEqual(try Data(contentsOf: b.appending(path: "Trail.md")), original)
      XCTAssertEqual(try Data(contentsOf: b.appending(path: "Photo.png")), blob)
      XCTAssertEqual(try Data(contentsOf: b.appending(path: "Diagram.cairnink")), ink)
      let restored = try Data(contentsOf: b.appending(path: large))
      XCTAssertEqual(restored, maximum)
      _ = try InkDocument.read(restored)
      XCTAssertEqual(
        try VaultIndex(VaultDisk(root: b)).backlinks("Diagram.cairnink"), ["Summary.md"])
      try Data("private edit".utf8).write(to: b.appending(path: "Trail.md"))
      do {
        try await two.apply(two.preview().plan)
        XCTFail("Viewer uploaded an edit")
      } catch SyncFault.http(403) {}
      let rejected = await two.hasPendingWork
      XCTAssertFalse(rejected)
      try await two.discardPendingWork()
      let cleared = await two.hasPendingWork
      XCTAssertFalse(cleared)
      let next = try await two.preview()
      XCTAssertEqual(next.queued, 0)
      XCTAssertTrue(next.plan.uploads)
      XCTAssertFalse(next.canApply)
      XCTAssertEqual(try Data(contentsOf: b.appending(path: "Trail.md")), Data("private edit".utf8))
      return
    }
    let otherWindow = try VaultSync(
      root: a, scope: "Share", pair: pair, storage: root.appending(path: "sa"))
    let plan = try await one.preview()
    XCTAssertFalse(plan.liveSafe)
    XCTAssertEqual(plan.access, .editor)
    XCTAssertEqual(plan.plan.result.count, 5)
    XCTAssertFalse(plan.notices.isEmpty)
    try await one.apply(plan.plan)
    do {
      _ = try await otherWindow.preview()
      XCTFail("Stale window reused its cached cursor")
    } catch SyncFault.historyChanged {}
    let first = plan.plan.target
    let other = b.appending(path: "Trail.md")
    let join = try await two.preview()
    XCTAssertFalse(fm.fileExists(atPath: other.path))
    try await two.apply(join.plan)
    XCTAssertEqual(try Data(contentsOf: other), original)
    XCTAssertEqual(try Data(contentsOf: b.appending(path: "Photo.png")), blob)
    XCTAssertFalse(fm.fileExists(atPath: b.appending(path: "outside.png").path))
    XCTAssertEqual(try Data(contentsOf: b.appending(path: large)), maximum)
    let coeditor = try VaultSync(root: a, scope: "Share", pair: pair, storage: root.appending(path: "sa"))
    let reopenedBase = try await coeditor.liveBase(path: "Trail.md")
    let (installed, openedFile, cache) = try XCTUnwrap(reopenedBase)
    let role = await coeditor.liveAccess
    XCTAssertEqual(role, .editor)
    let session = try await LiveSync(pair: pair, privateAccess: role, version: installed,
      file: openedFile, state: cache, name: "Writer")
    _ = try await session.reconcile(String(decoding: original, as: UTF8.self), selection: NSRange())
    try fm.removeItem(at: scope.appending(path: large))
    let sharedPlan = try await one.preview(deleteMissing: true, coedit: true).plan
    let unopened = try XCTUnwrap(sharedPlan.result.first { $0.path == "Summary.md" })
    XCTAssertNil(unopened.document)
    try await one.apply(sharedPlan)
    try await two.apply(two.preview().plan)
    let current = try await two.liveBase(path: "Trail.md")
    let (version, file, _) = try XCTUnwrap(current)
    XCTAssertNotEqual(version, first)
    XCTAssertEqual(file.document?.lineage, first)
    let previous = try XCTUnwrap(plan.plan.result.first { $0.path == "Trail.md" })
    let liveKey = LiveHistory.privateKey(pair)
    XCTAssertEqual(LiveHistory.room(share: pair.share, key: liveKey, file: previous, version: first),
      LiveHistory.room(share: pair.share, key: liveKey, file: file, version: version))
    try await exerciseDrawingSync(one: one, two: two, a: scope, b: b, original: ink)
    try Data("🌲 lake 🐟 at sunrise\r\n![[../outside.png]]".utf8).write(to: note)
    try Data("🌲 lake at dawn\r\n![[../outside.png]]".utf8).write(to: other)
    let stale = try await two.preview()
    try await one.apply(one.preview().plan)
    do {
      try await two.apply(stale.plan)
      XCTFail("stale upload")
    } catch SyncFault.historyChanged {}
    try await two.apply(two.preview().plan)
    try await one.apply(one.preview().plan)
    XCTAssertEqual(try Data(contentsOf: note), try Data(contentsOf: other))
    XCTAssertTrue(try String(contentsOf: note, encoding: .utf8).contains("lake 🐟 at dawn"))
    let moved = scope.appending(path: "Moved.md")
    try fm.moveItem(at: note, to: moved)
    try await one.apply(one.preview().plan)
    let external = Data("external edit".utf8)
    let before = try await two.preview()
    try external.write(to: other)
    do {
      try await two.apply(before.plan)
      XCTFail("overwrote external edit")
    } catch NoteError.changed {}
    try await two.apply(two.preview().plan)
    XCTAssertEqual(try Data(contentsOf: b.appending(path: "Moved.md")), external)
    try await one.apply(one.preview().plan)
    try fm.removeItem(at: moved)
    let safe = try await one.preview()
    XCTAssertFalse(safe.liveSafe)
    XCTAssertFalse(safe.plan.uploads)
    try await one.apply(one.preview(deleteMissing: true).plan)
    let retained = Data("saved while offline".utf8)
    try retained.write(to: b.appending(path: "Moved.md"))
    let conflict = try await two.preview()
    XCTAssertFalse(conflict.liveSafe)
    XCTAssertFalse(conflict.plan.warnings.isEmpty)
    try await two.apply(conflict.plan)
    XCTAssertEqual(try Data(contentsOf: b.appending(path: "Moved recovered 1.md")), retained)
    let clean = try await two.preview()
    XCTAssertTrue(clean.plan.changes.isEmpty)
    try await two.apply(two.restore(first))
    XCTAssertEqual(try Data(contentsOf: b.appending(path: large)), maximum)
    XCTAssertEqual(try Data(contentsOf: other), original)
    let reopened = try VaultSync(
      root: b, scope: "", pair: pair, storage: root.appending(path: "sb"))
    let final = try await reopened.preview()
    XCTAssertTrue(final.plan.changes.isEmpty)
    XCTAssertGreaterThan(final.history.count, 4)
    try await checkAutomaticVault(
      root.appending(path: "automatic"), pair: pair, remote: reopened, remoteVault: b)
    #if os(macOS)
      try await checkCoeditingAfterInstall(
        root.appending(path: "coediting"), pair: pair, remote: reopened, remoteVault: b)
    #endif
    let placeholder = scope.appending(path: ".unavailable.md.icloud")
    try Data().write(to: placeholder)
    do {
      _ = try await one.preview(deleteMissing: true)
      XCTFail("Ignored cloud placeholder")
    } catch NoteError.unavailable {}
    try fm.removeItem(at: scope)
    do {
      _ = try await one.preview(deleteMissing: true)
      XCTFail("lost folder")
    } catch {}
  }

  private func exerciseDrawingSync(one: VaultSync, two: VaultSync, a: URL, b: URL, original: Data)
    async throws
  {
    let diskA = VaultDisk(root: a)
    let diskB = VaultDisk(root: b)
    let path = "Diagram.cairnink"
    let moved = "Sketches/Map.cairnink"
    let index = try VaultIndex(diskA)
    XCTAssertEqual(try diskB.file(path).read(), original)
    try diskA.move(index.plan(from: path, to: moved))
    try await one.apply(one.preview().plan)
    try await two.apply(two.preview().plan)
    let after = try VaultIndex(diskB)
    XCTAssertEqual(after.backlinks(moved), ["Summary.md"])
    XCTAssertEqual(after.links["Summary.md"]?.first?.fragment, "^diagram")
    XCTAssertEqual(try diskB.file(moved).read(), original)

    func edit(_ label: String) throws -> Data {
      var drawing = try InkDocument.read(original)
      drawing.pages[0].boxes[0].text = label
      return try writeInk(original: original, edited: drawing.encoded())
    }

    // Independent edits converge on one drawing across both clients.
    var pinned = try InkDocument.read(original)
    pinned.pages[0].pins[0].x += 5
    let pinEdit = try writeInk(original: original, edited: pinned.encoded())
    let textEdit = try edit("Contour")
    try diskA.file(moved).replace(pinEdit, expecting: original)
    try diskB.file(moved).replace(textEdit, expecting: original)
    try await one.apply(one.preview().plan)
    let combined = try await two.preview()
    XCTAssertTrue(combined.plan.warnings.isEmpty)
    try await two.apply(combined.plan)
    try await one.apply(one.preview().plan)
    let merged = try diskA.file(moved).read()
    XCTAssertEqual(try diskB.file(moved).read(), merged)
    let page = try InkDocument.read(merged).pages[0]
    XCTAssertEqual(page.pins, pinned.pages[0].pins)
    XCTAssertEqual(page.boxes[0].text, "Contour")

    // Both devices edit the same base before either publishes.
    let first = try edit("Summit")
    let second = try edit("Meadow")
    try diskA.file(moved).replace(first, expecting: merged)
    try diskB.file(moved).replace(second, expecting: merged)
    try await one.apply(one.preview().plan)
    let conflict = try await two.preview()
    XCTAssertFalse(conflict.liveSafe)
    XCTAssertFalse(conflict.plan.warnings.isEmpty)
    try await two.apply(conflict.plan)
    try await one.apply(one.preview().plan)
    let copy = "Sketches/Map recovered 1.cairnink"
    for disk in [diskA, diskB] {
      XCTAssertEqual(try disk.file(moved).read(), first)
      XCTAssertEqual(try disk.file(copy).read(), second)
      let rebuilt = try VaultIndex(disk)
      XCTAssertEqual(rebuilt.search("content:Meadow"), [copy])
      XCTAssertEqual(rebuilt.backlinks(moved), ["Summary.md"])
      XCTAssertTrue(rebuilt.backlinks(copy).isEmpty)
    }

    // The deleted version goes to local Trash. A concurrent edit survives
    // on both devices without reusing the existing recovery name.
    try diskA.trash(moved, expecting: first)
    let late = try edit("Pond")
    try diskB.file(moved).replace(late, expecting: first)
    try await one.apply(one.preview(deleteMissing: true).plan)
    let deleted = try await two.preview()
    XCTAssertFalse(deleted.liveSafe)
    try await two.apply(deleted.plan)
    try await one.apply(one.preview().plan)
    for disk in [diskA, diskB] {
      let rebuilt = try VaultIndex(disk)
      XCTAssertFalse(rebuilt.drawings.contains(moved))
      XCTAssertEqual(try disk.file("Sketches/Map recovered 2.cairnink").read(), late)
      XCTAssertEqual(try disk.file(copy).read(), second)
      XCTAssertTrue(rebuilt.trash.contains { $0.path == moved })
    }
  }

  #if os(macOS)
    /// The open editor keeps an edit that arrived only through a snapshot, even
    /// when coediting restarts before the editor has reloaded (#230).
    @MainActor private func checkCoeditingAfterInstall(
      _ vault: URL, pair: SyncPair, remote: VaultSync, remoteVault: URL
    ) async throws {
      func wait(_ what: String, until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(done(), what)
      }
      let path = "Coedited.md"
      let before = Data("one\ntwo\n".utf8)
      let after = Data("one\ntwo\nremote\n".utf8)
      try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
      try before.write(to: remoteVault.appending(path: path))
      try await remote.apply(remote.preview().plan)
      let client = try await VaultSync.connect(root: vault, scope: "", pair: pair)
      try await client.apply(client.preview().plan)
      let connection = SavedPair(pair: pair, folder: "", live: true, coedit: true)
      try SavedPair.store(vault, replacing: [], with: [connection])
      defer { try? SavedPair.store(vault, replacing: [connection], with: []) }

      let library = Library()
      library.open(vault, select: path)
      try await wait("vault opens") { !library.loading && library.selection == path }
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.titled],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(
        rootView: NotePanes(library: library, root: vault, path: path)
          .environmentObject(SidebarInset()).environment(\.scenePhase, .active))
      window.orderFront(nil)
      defer { window.contentView = nil; window.orderOut(nil) }
      let state = try SyncFileAction.directory(root: vault, scope: "", pair: pair, storage: nil)
        .appending(path: pair.share)
      func checkpoints() -> [String: Data] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: state.path)) ?? []
        return Dictionary(uniqueKeysWithValues: names.filter { $0.hasPrefix("live-") }.compactMap {
          name in (try? Data(contentsOf: state.appending(path: name))).map { (name, $0) }
        })
      }
      try await wait("coediting starts") { !checkpoints().isEmpty }

      try after.write(to: remoteVault.appending(path: path))
      try await remote.apply(remote.preview(coedit: true).plan)
      let first = library.liveSession
      let cached = checkpoints()
      // A single pass installs and restarts coediting without reloading the editor.
      await library.watchShares(vault, once: true)
      XCTAssertEqual(try Data(contentsOf: vault.appending(path: path)), after)
      try await wait("coediting restarts") {
        library.liveSession != nil && library.liveSession !== first
      }
      try await Task.sleep(for: .seconds(1))
      XCTAssertEqual(library.composer?.liveText, String(decoding: before, as: UTF8.self))
      XCTAssertEqual(checkpoints(), cached, "Stale editor text reached the shared document")

      try await library.refreshSyncIndex(vault, account: SyncIdentity.account(vault))
      try await wait("coediting resumes") { checkpoints() != cached }
      XCTAssertEqual(library.composer?.liveText, String(decoding: after, as: UTF8.self))
      XCTAssertFalse(library.dirty)
      let base = try await VaultSync.connect(root: vault, scope: "", pair: pair).liveBase(path: path)
      let (version, file, _) = try XCTUnwrap(base)
      XCTAssertNotNil(file.document)
      let resumed = try LiveSync(
        pair: pair, privateAccess: .editor, version: version, file: file, state: state, name: "T")
      try await resumed.pull()
      XCTAssertEqual(
        try resumed.reconcile(String(decoding: after, as: UTF8.self), selection: NSRange()).0,
        String(decoding: after, as: UTF8.self))
    }
  #endif

  @MainActor private func checkAutomaticVault(
    _ vault: URL, pair: SyncPair, remote: VaultSync, remoteVault: URL
  ) async throws
  {
    try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
    let client = try await VaultSync.connect(root: vault, scope: "", pair: pair)
    try await client.apply(client.preview().plan)
    let connection = SavedPair(pair: pair, folder: "", live: true)
    try SavedPair.store(vault, replacing: [], with: [connection])
    defer { try? SavedPair.store(vault, replacing: [connection], with: []) }
    let library = Library()
    library.root = vault
    let added = Data("updated outside the app".utf8)
    try added.write(to: vault.appending(path: "New.md"))
    library.dirty = true
    await library.watchShares(vault, once: true)
    let skipped = try await remote.preview()
    XCTAssertNil(skipped.plan.output["New.md"])
    library.dirty = false
    let foreground = Task { await library.watchShares(vault, interval: .seconds(300)) }
    for _ in 0..<100 {
      if library.automaticSyncResults[""]?.hasPrefix("Synced") == true { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    foreground.cancel()
    await foreground.value
    let published = try await remote.preview()
    XCTAssertEqual(published.plan.output["New.md"], added)
    XCTAssertNil(library.syncProgress)
    XCTAssertTrue(library.syncMessage?.hasPrefix("Synced") == true)
    XCTAssertTrue(library.automaticSyncResults[""]?.hasPrefix("Synced") == true)
    let key = "capture." + VaultDisk(root: vault).state.lastPathComponent
    defer { UserDefaults.standard.removeObject(forKey: key) }
    try CaptureSettings(dailyTemplate: "New.md").save(vault)
    let note = vault.appending(path: "New.md")
    let moved = vault.appending(path: "Journal.md")
    try FileManager.default.moveItem(at: note, to: moved)
    await library.watchShares(vault, once: true)
    XCTAssertEqual(CaptureSettings.load(vault).dailyTemplate, "Journal.md")
    try FileManager.default.moveItem(at: moved, to: note)
    await library.watchShares(vault, once: true)
    XCTAssertEqual(CaptureSettings.load(vault).dailyTemplate, "New.md")
    let edit = "updated by the editor"
    library.stageDraft(
      DraftPipeline(), disk: VaultDisk(root: vault), path: "New.md", original: added, text: edit
    ) { _, _, _ in }
    XCTAssertTrue(library.autosave())
    XCTAssertEqual(library.automaticSyncResults[""], "Saved locally · awaiting sync")
    let nextEdit = "typed during automatic upload"
    var typed = false
    var lockedDuringUpload = false
    let busyObserver = library.$busy.sink { if $0 { lockedDuringUpload = true } }
    let statusObserver = library.$syncMessage.sink { message in
      guard !typed, message?.hasPrefix("Syncing ") == true else { return }
      typed = true
      library.stageDraft(
        DraftPipeline(), disk: VaultDisk(root: vault), path: "New.md",
        original: Data(edit.utf8), text: nextEdit
      ) { _, _, _ in }
    }
    defer { busyObserver.cancel(); statusObserver.cancel() }
    let poll = Task { await library.watchShares(vault, interval: .milliseconds(100)) }
    defer { poll.cancel() }
    for _ in 0..<250 {
      if library.automaticSyncResults[""]?.hasPrefix("Synced") == true { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    poll.cancel()
    await poll.value
    let uploaded = try await remote.preview()
    XCTAssertTrue(typed)
    XCTAssertFalse(lockedDuringUpload)
    XCTAssertEqual(uploaded.plan.output["New.md"], Data(nextEdit.utf8))
    // The peer inserts at the top. Type at the bottom while the editor still
    // holds the previous snapshot and the incoming version is already on disk.
    try await remote.apply(uploaded.plan)
    let incoming = "peer edit\n" + nextEdit
    try Data(incoming.utf8).write(to: remoteVault.appending(path: "New.md"))
    try await remote.apply(remote.preview().plan)
    XCTAssertTrue(library.select("New.md"))
    await library.watchShares(vault, once: true)
    XCTAssertEqual(try Data(contentsOf: vault.appending(path: "New.md")), Data(incoming.utf8))
    let local = nextEdit + "\nphone edit"
    var saved: Data?
    library.stageDraft(
      DraftPipeline(), disk: VaultDisk(root: vault), path: "New.md",
      original: Data(nextEdit.utf8), text: local
    ) { bytes, _, _ in saved = bytes }
    XCTAssertTrue(library.autosave())
    let merged = Data((incoming + "\nphone edit").utf8)
    XCTAssertEqual(saved, merged)
    let followup = Task { await library.watchShares(vault, interval: .milliseconds(100)) }
    defer { followup.cancel() }
    for _ in 0..<150 {
      if library.automaticSyncResults[""]?.hasPrefix("Synced") == true { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    followup.cancel()
    await followup.value
    let settled = try await remote.preview()
    XCTAssertEqual(settled.plan.output["New.md"], merged)
    XCTAssertFalse(lockedDuringUpload)
    // Publish both a local addition and an incoming change, then type again
    // before installation. Reopening must recognize our own published file.
    try await remote.apply(settled.plan)
    try Data("incoming".utf8).write(to: remoteVault.appending(path: "Peer.md"))
    try await remote.apply(remote.preview().plan)
    let extra = vault.appending(path: "Added.md")
    try Data("first".utf8).write(to: extra)
    let publisher = try await VaultSync.connect(root: vault, scope: "", pair: pair)
    let mixed = try await publisher.preview(automatic: true)
    XCTAssertTrue(mixed.plan.uploads)
    XCTAssertTrue(mixed.liveSafe)
    let deferred = try await publisher.apply(mixed.plan, canInstallAutomatically: { false })
    XCTAssertEqual(deferred, .deferred)
    try Data("second".utf8).write(to: extra)
    let restarted = try await VaultSync.connect(root: vault, scope: "", pair: pair)
    let retry = try await restarted.preview(automatic: true)
    XCTAssertTrue(retry.liveSafe)
    XCTAssertEqual(retry.plan.output["Added.md"], Data("second".utf8))
    XCTAssertEqual(retry.plan.output["Peer.md"], Data("incoming".utf8))
    try await restarted.apply(retry.plan, canInstallAutomatically: { true })
    try await remote.apply(remote.preview().plan)
    try FileManager.default.moveItem(
      at: remoteVault.appending(path: "New.md"), to: remoteVault.appending(path: "Renamed.md"))
    try await remote.apply(remote.preview().plan)
    let renamedEdit = String(decoding: merged, as: UTF8.self) + "\nkept typing"
    var typedAfterRename = false
    let renameObserver = library.$liveRevision.dropFirst().sink { _ in
      guard !typedAfterRename, library.selection == "New.md" else { return }
      typedAfterRename = true
      library.stageDraft(DraftPipeline(), disk: VaultDisk(root: vault), path: "New.md",
        original: merged, text: renamedEdit) { _, _, _ in }
    }
    let renamePoll = Task { await library.watchShares(vault, interval: .milliseconds(100)) }
    defer { renamePoll.cancel(); renameObserver.cancel() }
    for _ in 0..<200 {
      if typedAfterRename && library.selection == "Renamed.md"
        && library.automaticSyncResults[""]?.hasPrefix("Synced") == true { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    renamePoll.cancel()
    await renamePoll.value
    XCTAssertTrue(typedAfterRename)
    XCTAssertEqual(library.selection, "Renamed.md")
    XCTAssertFalse(FileManager.default.fileExists(atPath: vault.appending(path: "New.md").path))
    let renamed = try await remote.preview()
    XCTAssertEqual(renamed.plan.output["Renamed.md"], Data(renamedEdit.utf8))
    try FileManager.default.removeItem(at: vault.appending(path: "Renamed.md"))
    await library.watchShares(vault, once: true)
    XCTAssertTrue(library.syncMessage?.hasPrefix("Review changes") == true)
    XCTAssertEqual(library.automaticSyncResults[""], library.syncMessage)
  }

  func testTrashActionDuringUploadSurvivesBaselineAdvance() throws {
    let state = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: state) }
    let transition = SyncFileAction.Transition(from: UUID(), to: UUID())
    try JSONEncoder().encode(transition.from).write(to: state.appending(path: "applied.json"))
    try JSONEncoder().encode(transition).write(to: state.appending(path: "upload-transition.json"))
    try SyncFileAction.record(in: state, from: "Note.md", to: nil)
    let base = [SyncRevision(fileID: UUID(), path: "Note.md", bytes: Data())]
    let afterUpload = try SyncFileAction.read(
      in: state, baseline: transition.to, base: base, local: [:], inTrash: { _ in true })
    XCTAssertEqual(afterUpload.0, ["Note.md"])
    let later = try SyncFileAction.read(
      in: state, baseline: UUID(), base: base, local: [:], inTrash: { _ in true })
    XCTAssertTrue(later.0.isEmpty)
  }

  @MainActor func testPairingStorage() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let moved = root.appendingPathExtension("moved")
    let fm = FileManager.default
    try fm.createDirectory(
      at: root.appending(path: "Notes/Child"), withIntermediateDirectories: true)
    defer {
      try? fm.removeItem(at: root)
      try? fm.removeItem(at: moved)
    }
    let pair = SyncPair(
      server: URL(string: "https://example.invalid")!, share: String(repeating: "a", count: 32),
      token: String(repeating: "b", count: 64), key: Data(repeating: 5, count: 32))
    let saved = SavedPair(pair: pair, folder: "Notes")
    XCTAssertEqual(try SavedPair.decode(JSONEncoder().encode(saved)), [saved])
    try SavedPair.store(root, replacing: [], with: [saved])
    let child = root.appending(path: "Notes/Child")
    XCTAssertThrowsError(try SavedPair.store(child, replacing: [], with: [saved]))
    let second = SyncPair(
      server: pair.server, share: String(repeating: "c", count: 32), token: pair.token,
      key: pair.key)
    for name in ["NOTES/Child", ""] {
      XCTAssertThrowsError(
        try SavedPair.store(
          root, replacing: [saved], with: [saved, SavedPair(pair: second, folder: name)]))
    }
    XCTAssertThrowsError(
      try SavedPair.store(
        root, replacing: [saved], with: [saved, SavedPair(pair: pair, folder: "Elsewhere")]))
    let other = SavedPair(pair: second, folder: "Elsewhere")
    try SavedPair.store(root, replacing: [saved], with: [saved, other])
    XCTAssertThrowsError(try SavedPair.store(root, replacing: [saved], with: []))
    let original = try SyncIdentity.account(root)
    try fm.moveItem(at: root, to: moved)
    XCTAssertEqual(try SyncIdentity.account(moved), original)
    XCTAssertEqual(try SavedPair.read(moved), [saved, other])
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    XCTAssertTrue(try SavedPair.read(root).isEmpty)
    try SavedPair.store(moved, replacing: [saved, other], with: [other])
    XCTAssertEqual(try SavedPair.read(moved), [other])
    try SavedPair.store(moved, replacing: [other], with: [])
    XCTAssertTrue(try SavedPair.read(moved).isEmpty)
  }

  @MainActor func testLiveFolder() async throws {
    let config = (ProcessInfo.processInfo.environment["CAIRN_TEST_PAIR"] ?? "").components(
      separatedBy: ":")
    guard config.count >= 8 else { throw XCTSkip("Use scripts/roundtrip.sh") }
    let key = Data(SHA256.hash(data: Data(config[3].utf8)))
    let raw: [String: Any] = [
      "share": config[6], "token": config[7], "key": key.base64EncodedString(), "owner": true,
      "folderOnly": true, "server": "http://127.0.0.1:" + config[0],
    ]
    let owner = try SyncPair(
      code: JSONSerialization.data(withJSONObject: raw).base64EncodedString())
    let invitation = try await owner.invite(owner.membership(), label: "Reader", role: "viewer")
    let ticket = try SyncPair(code: invitation)
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    let source = root.appending(path: "Source")
    let dest = root.appending(path: "Dest")
    for folder in [source, dest] {
      try fm.createDirectory(at: folder.appending(path: "Share"), withIntermediateDirectories: true)
    }
    defer { try? fm.removeItem(at: root) }
    let file = source.appending(path: "Share/Plan.md")
    let target = dest.appending(path: "Share/Plan.md")
    try Data("one".utf8).write(to: file)
    let writer = try await VaultSync.connect(
      root: source, scope: "Share", pair: owner, storage: root.appending(path: "server-state"))
    try await writer.apply(writer.preview().plan)
    let pending = SavedPair(pair: ticket, folder: "Share", pendingToken: SyncPair.randomToken())
    try SavedPair.store(dest, replacing: [], with: [pending])
    // Simulate a lost response and reopen using only the saved credentials.
    _ = try await ticket.claim(device: XCTUnwrap(pending.pendingToken))
    let resumed = try XCTUnwrap(SavedPair.read(dest).first)
    let guest = try await resumed.pair.claim(device: XCTUnwrap(resumed.pendingToken))
    let reader = try await VaultSync.connect(root: dest, scope: "Share", pair: guest)
    try await reader.apply(reader.preview().plan)
    let saved = SavedPair(
      pair: guest, folder: "Share", live: true,
      folderIdentity: try SyncIdentity.account(dest.appending(path: "Share")))
    try SavedPair.store(dest, replacing: [pending], with: [saved])
    defer { try? SavedPair.store(dest, replacing: [saved], with: []) }
    let library = Library()
    library.root = dest
    library.index = try VaultIndex(VaultDisk(root: dest))
    XCTAssertTrue(library.select("Share/Plan.md"))
    let editor = library.editorRevision
    var lockedDuringDownload = false
    let busyObserver = library.$busy.sink { if $0 { lockedDuringDownload = true } }
    let loadingObserver = library.$loading.sink { if $0 { lockedDuringDownload = true } }
    defer { busyObserver.cancel(); loadingObserver.cancel() }
    let other = Library()
    other.root = dest
    other.index = try VaultIndex(VaultDisk(root: dest))
    other.dirty = true
    let second = Task { await other.watchShares(dest, interval: .milliseconds(100)) }
    defer { second.cancel() }
    try Data("two".utf8).write(to: file)
    let change = try await writer.preview()
    XCTAssertTrue(change.liveSafe)
    try await writer.apply(change.plan)
    // A draft arriving after the preview must defer the incoming install.
    let observer = library.$syncMessage.sink { message in
      if message?.hasPrefix("Syncing ") == true { library.dirty = true }
    }
    await library.watchShares(dest, once: true)
    observer.cancel()
    XCTAssertTrue(library.dirty)
    XCTAssertEqual(try Data(contentsOf: target), Data("one".utf8))
    let pendingInstall = await reader.hasPendingWork
    XCTAssertFalse(pendingInstall)
    // A failed install must not leave the open note waiting for an update.
    let share = dest.appending(path: "Share").path
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: share)
    library.dirty = false
    await library.watchShares(dest, once: true)
    library.dirty = true
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: share)
    XCTAssertTrue(library.syncNeedsAttention)
    XCTAssertNil(library.incomingNote)
    let task = Task { await library.watchShares(dest, interval: .milliseconds(100)) }
    defer { task.cancel() }
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(try Data(contentsOf: target), Data("one".utf8))
    library.dirty = false
    for _ in 0..<100 {
      if library.index.text["Share/Plan.md"] == "two" { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(try Data(contentsOf: target), Data("two".utf8))
    XCTAssertEqual(library.index.text["Share/Plan.md"], "two")
    XCTAssertEqual(other.index.text["Share/Plan.md"], "one")
    other.dirty = false
    for _ in 0..<100 {
      if other.index.text["Share/Plan.md"] == "two" { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(other.index.text["Share/Plan.md"], "two")
    XCTAssertEqual(library.editorRevision, editor)
    XCTAssertFalse(lockedDuringDownload)

    // Quitting before the baseline is saved must not leave a bookmark on the old name.
    task.cancel()
    second.cancel()
    await task.value
    await second.value
    let settings = WorkspaceSettings.key(dest)
    defer { UserDefaults.standard.removeObject(forKey: settings) }
    UserDefaults.standard.set(
      try JSONEncoder().encode(WorkspaceSettings(bookmarks: ["Share/Plan.md"])), forKey: settings)
    func bookmarks() -> [String] {
      WorkspaceSettings.decode(UserDefaults.standard.data(forKey: settings) ?? Data()).bookmarks
    }
    try fm.moveItem(at: file, to: source.appending(path: "Share/Trip.md"))
    try await writer.apply(writer.preview().plan)
    let baseline = try SyncFileAction.directory(root: dest, scope: "Share", pair: guest, storage: nil)
      .appending(path: guest.share).appending(path: "applied.json")
    let prior = try Data(contentsOf: baseline)
    let blocker = library.$syncMessage.sink { message in
      guard message?.hasPrefix("Syncing ") == true else { return }
      try? fm.removeItem(at: baseline)
      try? fm.createDirectory(at: baseline, withIntermediateDirectories: false)
    }
    await library.watchShares(dest, once: true)
    blocker.cancel()
    XCTAssertTrue(library.syncNeedsAttention)
    XCTAssertTrue(fm.fileExists(atPath: dest.appending(path: "Share/Trip.md").path))
    XCTAssertEqual(bookmarks(), ["Share/Trip.md"])
    try fm.removeItem(at: baseline)
    try prior.write(to: baseline)
    await library.watchShares(dest, once: true)
    XCTAssertFalse(library.syncNeedsAttention)
    XCTAssertNotEqual(try Data(contentsOf: baseline), prior)
    XCTAssertEqual(bookmarks(), ["Share/Trip.md"])
  }

  func testAbandonedUploadIsNotReplayed() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let share = String(repeating: "a", count: 32)
    let client = try PrivateSync(
      root: root, port: 47392, share: share,
      token: String(repeating: "b", count: 64), key: SymmetricKey(size: .bits256))
    let queue = root.appending(path: share).appending(path: "outbox.json")
    try await client.stagePart(Data("abandoned".utf8))
    let first = try Data(contentsOf: queue)
    try await client.stagePart(Data("abandoned".utf8))
    XCTAssertEqual(try Data(contentsOf: queue), first)
    try await client.stagePart(Data("approved".utf8))
    let pending = await client.pending
    XCTAssertEqual(pending, 1)
    XCTAssertNotEqual(try Data(contentsOf: queue), first)
    try await client.stagePart(nil)
    let empty = await client.pending
    XCTAssertEqual(empty, 0)
  }

  func testRecoveryPreservesNewFilesAndRelativeLinks() throws {
    let path = "Trips/Camp.md"
    let remote = SyncRevision(fileID: UUID(), path: path, bytes: Data("new".utf8))
    let before = [path: Data("old".utf8)]
    let version = UUID()
    let pending = SyncPlan(
      parent: version, target: version, local: before, result: [remote], changes: [], warnings: [])
    let local = [path: Data("[map](map.pdf)".utf8), "Trips/Journal.md": Data("today".utf8)]
    XCTAssertFalse(pending.needsReplay(local))
    XCTAssertTrue(pending.needsReplay([path: remote.bytes]))
    let recovery = pending.recovery(local)
    XCTAssertEqual(recovery.output["Trips/Journal.md"], local["Trips/Journal.md"])
    XCTAssertEqual(recovery.output["Trips/Camp recovered 1.md"], local[path])
    XCTAssertEqual(recovery.output[path], remote.bytes)
  }

  func testMovedAndReplacedFolderCannotReceiveAnInstall() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let original = root.appending(path: "Trips")
    let moved = root.appending(path: "Travel")
    try fm.createDirectory(at: original, withIntermediateDirectories: true)
    let identity = try SyncIdentity.account(original)
    let folder = try SyncFolder(root: root, folder: "Trips", expectedIdentity: identity)
    let file = SyncRevision(fileID: UUID(), path: "Plan.md", bytes: Data("remote".utf8))
    let plan = try SyncPlan.make(
      base: [], remote: [file], local: folder.scan(), parent: UUID(), deleteMissing: false)
    try fm.moveItem(at: original, to: moved)
    XCTAssertThrowsError(try folder.scan())
    XCTAssertThrowsError(try folder.install(plan))
    XCTAssertFalse(fm.fileExists(atPath: original.path))
    try fm.createDirectory(at: original, withIntermediateDirectories: false)
    XCTAssertThrowsError(try SyncFolder(root: root, folder: "Trips", expectedIdentity: identity))
    XCTAssertThrowsError(try folder.install(plan))
    XCTAssertTrue(try fm.contentsOfDirectory(atPath: original.path).isEmpty)
    XCTAssertTrue(try fm.contentsOfDirectory(atPath: moved.path).isEmpty)
  }

  func testInvalidDestinations() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = try SyncFolder(root: root, folder: "")
    func file(_ path: String) -> SyncRevision {
      SyncRevision(fileID: UUID(), path: path, bytes: Data())
    }
    XCTAssertThrowsError(try folder.checkDestinations([file("../escape")]))
    XCTAssertThrowsError(try folder.checkDestinations([file("note\0suffix")]))
    XCTAssertThrowsError(try folder.checkDestinations([file(".obsidian/config")]))
    XCTAssertThrowsError(try folder.checkDestinations([file("a"), file("A/b")]))
    XCTAssertThrowsError(try folder.checkDestinations([file("a.md"), file("A.md")]))
  }

  func testCaseCollision() throws {
    let file = SyncRevision(fileID: UUID(), path: "Camp.md", bytes: Data("one".utf8))
    let other = Data("two".utf8)
    let plan = try SyncPlan.make(
      base: [], remote: [file], local: ["camp.md": other], parent: UUID(), deleteMissing: false)
    XCTAssertEqual(plan.output.count, 2)
    XCTAssertTrue(plan.output.values.contains(other))
    XCTAssertTrue(plan.output.values.contains(file.bytes))
  }
}
