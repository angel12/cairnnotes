import CryptoKit
import XCTest

@testable import Cairn

final class SyncTests: XCTestCase {
  func testVaultSync() async throws {
    let config = (ProcessInfo.processInfo.environment["CAIRN_TEST_PAIR"] ?? "").components(
      separatedBy: ":")
    guard config.count == 6 else { throw XCTSkip("Use scripts/roundtrip.sh") }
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
    let one = try VaultSync(
      root: a, scope: "Share", pair: pair, storage: root.appending(path: "sa"))
    let two = try VaultSync(
      root: b, scope: "", pair: SyncPair(code: code), storage: root.appending(path: "sb"))
    if config[1] == "restore" {
      let clean = try await two.preview()
      XCTAssertGreaterThan(clean.history.count, 4)
      XCTAssertFalse(clean.plan.uploads)
      try await two.apply(clean.plan)
      XCTAssertEqual(try Data(contentsOf: b.appending(path: "Trail.md")), original)
      XCTAssertEqual(try Data(contentsOf: b.appending(path: "Photo.png")), blob)
      try Data("private edit".utf8).write(to: b.appending(path: "Trail.md"))
      do {
        try await two.apply(two.preview().plan)
        XCTFail("Viewer uploaded an edit")
      } catch SyncFault.http(403) {}
      let rejected = await two.hasPendingWork
      XCTAssertTrue(rejected)
      try await two.discardPendingWork()
      let cleared = await two.hasPendingWork
      XCTAssertFalse(cleared)
      let next = try await two.preview()
      XCTAssertEqual(next.queued, 0)
      XCTAssertTrue(next.plan.uploads)
      XCTAssertEqual(try Data(contentsOf: b.appending(path: "Trail.md")), Data("private edit".utf8))
      return
    }
    let otherWindow = try VaultSync(
      root: a, scope: "Share", pair: pair, storage: root.appending(path: "sa"))
    let plan = try await one.preview()
    XCTAssertEqual(plan.plan.result.count, 2)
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
    XCTAssertFalse(safe.plan.uploads)
    try await one.apply(one.preview(deleteMissing: true).plan)
    let retained = Data("saved while offline".utf8)
    try retained.write(to: b.appending(path: "Moved.md"))
    let conflict = try await two.preview()
    XCTAssertFalse(conflict.plan.warnings.isEmpty)
    try await two.apply(conflict.plan)
    XCTAssertEqual(try Data(contentsOf: b.appending(path: "Moved recovered 1.md")), retained)
    let clean = try await two.preview()
    XCTAssertTrue(clean.plan.changes.isEmpty)
    try await two.apply(two.restore(first))
    XCTAssertEqual(try Data(contentsOf: other), original)
    let reopened = try VaultSync(
      root: b, scope: "", pair: pair, storage: root.appending(path: "sb"))
    let final = try await reopened.preview()
    XCTAssertTrue(final.plan.changes.isEmpty)
    XCTAssertGreaterThan(final.history.count, 4)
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

  func testPairingStorage() throws {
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
    try saved.save(root)
    defer { try? SavedPair.remove(root) }
    XCTAssertEqual(try SavedPair.read(root)?.pair.key, pair.key)
    XCTAssertThrowsError(try SavedPair(pair: pair, folder: "Elsewhere").save(root))
    let child = root.appending(path: "Notes/Child")
    defer { try? SavedPair.remove(child) }
    XCTAssertThrowsError(try saved.save(child))
    let original = try SyncIdentity.account(root)
    try fm.moveItem(at: root, to: moved)
    defer { try? SavedPair.remove(moved) }
    XCTAssertEqual(try SyncIdentity.account(moved), original)
    XCTAssertEqual(try SavedPair.read(moved)?.pair.key, pair.key)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    XCTAssertNil(try SavedPair.read(root))
    try SavedPair.remove(moved)
    XCTAssertNil(try SavedPair.read(moved))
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

  func testCollisionAndOverlap() throws {
    let file = SyncRevision(fileID: UUID(), path: "Camp.md", bytes: Data("one".utf8))
    let other = Data("two".utf8)
    let plan = try SyncPlan.make(
      base: [], remote: [file], local: ["camp.md": other], parent: UUID(), deleteMissing: false)
    XCTAssertEqual(plan.output.count, 2)
    XCTAssertTrue(plan.output.values.contains(other))
    XCTAssertTrue(plan.output.values.contains(file.bytes))
    let edited = SyncRevision(fileID: file.fileID, path: file.path, bytes: Data("different".utf8))
    let conflict = try SyncPlan.make(
      base: [file], remote: [edited], local: [file.path: other], parent: UUID(),
      deleteMissing: false)
    XCTAssertEqual(conflict.output.count, 2)
  }
}
