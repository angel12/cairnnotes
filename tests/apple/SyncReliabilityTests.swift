import CryptoKit
import XCTest

@testable import Cairn

/// Sync safety rules that run without a server: journal recovery, removal limits,
/// unsyncable names, co-editing fallback, consent records and stale registrations.
final class SyncReliabilityTests: XCTestCase {
  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  func testCoordinatedPollDetectsReplacementAndInPlaceWrites() throws {
    let root = try temporaryDirectory()
    let url = root.appending(path: "A.md")
    let folder = try SyncFolder(root: root, folder: "")
    let cache = PollReadCache()
    let fm = FileManager.default
    let stamp = Date(timeIntervalSince1970: 1700000000)
    for (i, text) in ["old", "new", "end"].enumerated() {
      try Data(text.utf8).write(to: url, options: i == 2 ? .atomic : [])
      try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
      for _ in 0..<2 {
        let scan = try folder.inventory(pollCache: cache)
        XCTAssertEqual(scan.files["A.md"], Data(text.utf8))
      }
    }
    let info = try url.resourceValues(forKeys: [
      .generationIdentifierKey, .fileResourceIdentifierKey, .volumeIsLocalKey,
    ])
    if info.volumeIsLocal == true, info.generationIdentifier is Data,
      info.fileResourceIdentifier is Data, !fm.isUbiquitousItem(at: url)
    {
      XCTAssertEqual(cache.reusedBytes, 9)
    }
    try fm.removeItem(at: url)
    XCTAssertTrue(try folder.inventory(pollCache: cache).files.isEmpty)
  }

  private func hex(_ count: Int) -> String {
    String(repeating: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(), count: 2)
      .prefix(count).description
  }

  // MARK: #75 interrupted uploads

  private func uploadJournal(parent: UUID, local: [String: Data]) -> SyncPlan {
    SyncPlan(
      parent: parent, target: UUID(), local: local,
      result: local.map { SyncRevision(fileID: UUID(), path: $0.key, bytes: $0.value) },
      changes: local.keys.map { "Upload · " + $0 }, warnings: [])
  }

  func testUploadInterruptedBeforeCommitIsRetried() {
    let parent = UUID()
    let local = ["Note.md": Data("edited".utf8)]
    let journal = uploadJournal(parent: parent, local: local)
    // Journal written, then the task was cancelled or the network dropped before
    // the snapshot was committed: install always follows publish, so nothing changed.
    XCTAssertTrue(journal.isRetired(applied: parent, committed: false, current: local))
    // Edits saved since then do not matter: nothing of this journal was installed.
    XCTAssertTrue(
      journal.isRetired(applied: parent, committed: false, current: ["Note.md": Data("later".utf8)]))
    // A first sync that never committed is equally safe to plan again.
    XCTAssertTrue(journal.isRetired(applied: nil, committed: false, current: local))
  }

  func testCommittedUploadWithLostReplyStillReplays() {
    let parent = UUID()
    let local = ["Note.md": Data("edited".utf8)]
    let journal = uploadJournal(parent: parent, local: local)
    // The reply was lost but the server committed: the refreshed history has the target.
    XCTAssertFalse(journal.isRetired(applied: parent, committed: true, current: local))
    // Files still match what was published: finishing only records the baseline.
    let recovery = journal.recovery(local)
    XCTAssertTrue(recovery.finishes(journal))
    XCTAssertFalse(recovery.uploads)
    // An edit saved after the publish needs review, as before.
    let edited = journal.recovery(["Note.md": Data("after publish".utf8)])
    XCTAssertFalse(edited.finishes(journal))
    // A normal plan never counts as finishing a journal.
    XCTAssertFalse(uploadJournal(parent: journal.target, local: local).finishes(journal))
  }

  func testBaselineWrittenBeforeJournalRemovalIsRetired() {
    let parent = UUID()
    let local = ["Note.md": Data("edited".utf8)]
    let journal = uploadJournal(parent: parent, local: local)
    XCTAssertTrue(journal.isRetired(applied: journal.target, committed: true, current: local))
  }

  func testPartlyInstalledDownloadIsNotRetired() {
    let version = UUID()
    let file = SyncRevision(fileID: UUID(), path: "A.md", bytes: Data("remote".utf8))
    let journal = SyncPlan(
      parent: version, target: version, local: ["A.md": Data("old".utf8)], result: [file],
      changes: ["Write locally · A.md"], warnings: [])
    XCTAssertFalse(journal.isRetired(applied: UUID(), committed: true, current: ["A.md": file.bytes]))
    XCTAssertTrue(
      journal.isRetired(applied: UUID(), committed: true, current: ["A.md": Data("old".utf8)]))
  }

  // MARK: #116 removal limit

  func testAutomaticRemovalLimit() {
    XCTAssertFalse(SyncPlan.exceedsAutomaticRemovalLimit(0, of: 0))
    XCTAssertFalse(SyncPlan.exceedsAutomaticRemovalLimit(1, of: 1))
    XCTAssertTrue(SyncPlan.exceedsAutomaticRemovalLimit(2, of: 5))
    XCTAssertFalse(SyncPlan.exceedsAutomaticRemovalLimit(5, of: 50))
    XCTAssertTrue(SyncPlan.exceedsAutomaticRemovalLimit(6, of: 50))
    XCTAssertFalse(SyncPlan.exceedsAutomaticRemovalLimit(10, of: 5000))
    XCTAssertTrue(SyncPlan.exceedsAutomaticRemovalLimit(11, of: 5000))
  }

  func testEmptySnapshotExceedsTheLimitButMovesDoNot() throws {
    let base = (0..<20).map {
      SyncRevision(fileID: UUID(), path: "Note \($0).md", bytes: Data("text \($0)".utf8))
    }
    let local = Dictionary(uniqueKeysWithValues: base.map { ($0.path, $0.bytes) })
    let emptied = try SyncPlan.make(
      base: base, remote: [], local: local, parent: UUID(), deleteMissing: false)
    XCTAssertTrue(emptied.warnings.isEmpty)
    XCTAssertEqual(emptied.removals(moving: [:]), 20)
    XCTAssertTrue(SyncPlan.exceedsAutomaticRemovalLimit(20, of: local.count))
    let renamed = base.map {
      SyncRevision(fileID: $0.fileID, path: "Archive/" + $0.path, bytes: $0.bytes)
    }
    let moved = try SyncPlan.make(
      base: base, remote: renamed, local: local, parent: UUID(), deleteMissing: false)
    let moves = Dictionary(uniqueKeysWithValues: base.map { ($0.path, "Archive/" + $0.path) })
    XCTAssertEqual(moved.removals(moving: moves), 0)
  }

  // MARK: #118 reserved characters

  func testReservedNamesAreSkippedAndNamed() throws {
    let root = try temporaryDirectory()
    try Data("kept".utf8).write(to: root.appending(path: "Q&A?.pdf"))
    try FileManager.default.createDirectory(
      at: root.appending(path: "Why: notes"), withIntermediateDirectories: true)
    try Data("inner".utf8).write(to: root.appending(path: "Why: notes/Inside.md"))
    try Data("synced".utf8).write(to: root.appending(path: "Plan.md"))
    let folder = try SyncFolder(root: root, folder: "")
    let inventory = try folder.inventory()
    XCTAssertEqual(inventory.files, ["Plan.md": Data("synced".utf8)])
    XCTAssertEqual(inventory.skipped, ["Q&A?.pdf", "Why: notes/Inside.md"])
    XCTAssertEqual(try folder.scan(), inventory.files)
    // A skipped file is absent from the plan, never a removal, and survives install.
    let remote = SyncRevision(fileID: UUID(), path: "New.md", bytes: Data("new".utf8))
    let plan = try SyncPlan.make(
      base: [], remote: [remote], local: inventory.files, parent: UUID(), deleteMissing: true)
    XCTAssertFalse(plan.changes.contains { $0.contains("Q&A") })
    XCTAssertTrue(try folder.install(plan))
    XCTAssertEqual(try Data(contentsOf: root.appending(path: "Q&A?.pdf")), Data("kept".utf8))
    XCTAssertEqual(try Data(contentsOf: root.appending(path: "New.md")), remote.bytes)
    let preview = SyncPreview(
      plan: plan, history: [], queued: 0, notices: [], access: .editor, needsBaseline: false,
      liveSafe: true, skipped: inventory.skipped)
    XCTAssertEqual(preview.skippedNotice?.contains("Q&A?.pdf and 1 more"), true)
    // A remote name that cannot be written is named in the error.
    XCTAssertThrowsError(
      try folder.checkDestinations([SyncRevision(fileID: UUID(), path: "a|b.md", bytes: Data())])
    ) { error in
      XCTAssertTrue(error.localizedDescription.contains("a|b.md"))
    }
  }

  // MARK: #117 inconsistent co-editing state

  func testInconsistentCoeditingStateFallsBackToTextMerge() throws {
    let version = UUID()
    let history = LiveHistory(
      share: hex(32), key: SymmetricKey(size: .bits256), state: try temporaryDirectory(),
      version: version)
    let old = SyncRevision(fileID: UUID(), path: "Note.md", bytes: Data("one\ntwo\nthree\n".utf8))
    var remote = SyncRevision(
      fileID: old.fileID, path: old.path, bytes: Data("one\ntwo\nthree\nfour\n".utf8))
    remote.document = SyncDocument(lineage: version, state: liveSeed(body: "something else\n").bytes)
    for local in [old.bytes, Data("zero\none\ntwo\nthree\n".utf8)] {
      let plan = try SyncPlan.make(
        base: [old], remote: [remote], local: [old.path: local], parent: version,
        deleteMissing: false, history: history)
      XCTAssertTrue(plan.warnings.contains { $0.hasPrefix("Co-editing history") && $0.hasSuffix("Note.md") })
      let note = try XCTUnwrap(plan.result.first { $0.path == "Note.md" })
      XCTAssertNil(note.document)
      XCTAssertEqual(note.bytes, local + Data("four\n".utf8))
      // Published even when the bytes agree, so the mismatch does not recur.
      XCTAssertTrue(plan.uploads)
    }
    // A consistent state is still adopted.
    remote.document = SyncDocument(lineage: version, state: liveSeed(body: "one\ntwo\nthree\nfour\n").bytes)
    let plan = try SyncPlan.make(
      base: [old], remote: [remote], local: [old.path: old.bytes], parent: version,
      deleteMissing: false, history: history)
    XCTAssertTrue(plan.warnings.isEmpty)
    XCTAssertEqual(plan.result.first?.document, remote.document)
  }

  func testUnsavedLiveEditsSurviveADroppedCoeditingHistory() throws {
    let version = UUID()
    let history = LiveHistory(
      share: hex(32), key: SymmetricKey(size: .bits256), state: try temporaryDirectory(),
      version: version)
    let old = SyncRevision(fileID: UUID(), path: "Note.md", bytes: Data("one\ntwo\n".utf8))
    // Another device dropped the history and published plain text.
    let remote = SyncRevision(fileID: old.fileID, path: old.path, bytes: Data("one\ntwo\nthree\n".utf8))
    let seed = liveSeed(body: "one\ntwo\n")
    let typed = try edit(state: seed.bytes, body: "zero\none\ntwo\n", name: "")
    // The checkpoint was written while the file still held the old text.
    try history.storeCheckpoint(working: typed, disk: old.bytes, for: old)
    let plan = try SyncPlan.make(
      base: [old], remote: [remote], local: [old.path: old.bytes], parent: version,
      deleteMissing: false, history: history)
    let copy = try XCTUnwrap(plan.result.first { $0.path == "Note recovered 1.md" })
    XCTAssertEqual(String(decoding: copy.bytes, as: UTF8.self), "zero\none\ntwo\n")
    XCTAssertFalse(plan.warnings.isEmpty)
    // A checkpoint that matched the file when it was written holds nothing unsaved.
    try history.storeCheckpoint(working: typed, disk: Data("zero\none\ntwo\n".utf8), for: old)
    let quiet = try SyncPlan.make(
      base: [old], remote: [remote], local: [old.path: old.bytes], parent: version,
      deleteMissing: false, history: history)
    XCTAssertNil(quiet.result.first { $0.path.contains("recovered") })
  }

  // MARK: #120 consent records

  private func stateWithBaseline() throws -> (URL, UUID) {
    let state = try temporaryDirectory()
    let baseline = UUID()
    try JSONEncoder().encode(baseline).write(to: state.appending(path: "applied.json"))
    return (state, baseline)
  }

  func testTrashConsentNeedsTheFileInTrash() throws {
    let (state, baseline) = try stateWithBaseline()
    let base = [SyncRevision(fileID: UUID(), path: "Note.md", bytes: Data())]
    try SyncFileAction.record(in: state, from: "Note.md", to: nil)
    SyncFileAction.prune(in: state, baseline: baseline, local: [:])
    let digest = SyncFileAction.digest("Note.md")
    let trashed = try SyncFileAction.read(
      in: state, baseline: baseline, base: base, local: [:], inTrash: { $0 == digest })
    XCTAssertEqual(trashed.0, ["Note.md"])
    // Restored from Trash, then lost another way: review instead of propagating.
    let restored = try SyncFileAction.read(
      in: state, baseline: baseline, base: base, local: [:], inTrash: { _ in false })
    XCTAssertTrue(restored.0.isEmpty)
  }

  func testConsentEndsWhenTheFileReturnsOrTheBaselineMoves() throws {
    let (state, baseline) = try stateWithBaseline()
    let base = [SyncRevision(fileID: UUID(), path: "Note.md", bytes: Data())]
    let record = state.appending(path: "action-" + SyncFileAction.digest("Note.md"))
    // Trashed, then restored or recreated: seen again at the old path.
    try SyncFileAction.record(in: state, from: "Note.md", to: nil)
    // A scan taken before the note was trashed still lists it and proves nothing.
    SyncFileAction.prune(
      in: state, baseline: baseline, local: ["Note.md": Data()], scanned: .distantPast)
    XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
    SyncFileAction.prune(in: state, baseline: baseline, local: ["Note.md": Data()])
    XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
    let later = try SyncFileAction.read(
      in: state, baseline: baseline, base: base, local: [:], inTrash: { _ in true })
    XCTAssertTrue(later.0.isEmpty)
    // Consumed by a sync that advanced the baseline.
    try SyncFileAction.record(in: state, from: "Note.md", to: nil)
    SyncFileAction.prune(in: state, baseline: UUID(), local: [:])
    XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
    // A move record ends the same way once its source returns.
    try SyncFileAction.record(in: state, from: "Note.md", to: "Moved.md")
    SyncFileAction.prune(in: state, baseline: baseline, local: ["Note.md": Data(), "Moved.md": Data()])
    XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
    // Unreadable records grant nothing.
    try Data("damaged".utf8).write(to: record)
    SyncFileAction.prune(in: state, baseline: baseline, local: [:])
    XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
    // A live record for a missing file stays.
    try SyncFileAction.record(in: state, from: "Note.md", to: nil)
    SyncFileAction.prune(in: state, baseline: baseline, local: ["Other.md": Data()])
    XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
  }

  // MARK: #114 stale registrations

  @MainActor func testRestoredVaultCanAdoptOrForgetItsPreviousConnection() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: root.appending(path: "Notes/Child"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let pair = SyncPair(
      server: try XCTUnwrap(URL(string: "https://example.invalid")), share: hex(32), token: hex(64),
      key: Data(repeating: 7, count: 32))
    let saved = SavedPair(pair: pair, folder: "Notes")
    try SavedPair.store(root, replacing: [], with: [saved])
    let original = try SyncIdentity.account(root)
    XCTAssertTrue(try SavedPair.staleScopes(root).isEmpty)
    // A vault that is still present is never offered, even to a nested vault it blocks.
    let child = root.appending(path: "Notes/Child")
    XCTAssertTrue(try SavedPair.staleScopes(child).isEmpty)
    XCTAssertThrowsError(try SavedPair.forget(child, account: original))
    XCTAssertThrowsError(try SavedPair.adopt(child, account: original))

    // Restored from a backup to the same path: a new directory identity.
    func replaceRoot() throws {
      try fm.removeItem(at: root)
      try fm.createDirectory(at: root.appending(path: "Notes"), withIntermediateDirectories: true)
    }
    try replaceRoot()
    XCTAssertNotEqual(try SyncIdentity.account(root), original)
    XCTAssertTrue(try SavedPair.read(root).isEmpty)
    XCTAssertThrowsError(try SavedPair.preflight(root, entries: [saved]))
    XCTAssertEqual(try SavedPair.staleScopes(root).map(\.share), [pair.share])

    let adopted = try SavedPair.adopt(root, account: original)
    XCTAssertEqual(adopted.map(\.pair), [saved.pair])
    XCTAssertEqual(try SavedPair.read(root).map(\.pair), [saved.pair])
    XCTAssertNotNil(try SavedPair.read(root).first?.folderIdentity)
    XCTAssertTrue(try SavedPair.saved(account: original).isEmpty)
    XCTAssertTrue(try SavedPair.staleScopes(root).isEmpty)

    // Restored again, and this time forgotten.
    let second = try SyncIdentity.account(root)
    try replaceRoot()
    XCTAssertEqual(try SavedPair.staleScopes(root).map(\.account), [second])
    try SavedPair.forget(root, account: second)
    XCTAssertTrue(try SavedPair.saved(account: second).isEmpty)
    XCTAssertTrue(try SavedPair.staleScopes(root).isEmpty)
    try SavedPair.preflight(root, entries: [saved])
  }
}
