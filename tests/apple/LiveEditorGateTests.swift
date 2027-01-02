import XCTest

@testable import Cairn

/// A coediting session must not publish text the editor has yet to reload (#230).
@MainActor final class LiveEditorGateTests: XCTestCase {
  private let path = "Plan.md"
  private let before = Data("one\ntwo\n".utf8)
  private let after = Data("one\ntwo\nremote\n".utf8)
  private let pair = SyncPair(
    server: URL(string: "http://127.0.0.1:9")!, share: String(repeating: "a", count: 32),
    token: String(repeating: "b", count: 64), key: Data(repeating: 7, count: 32))
  private let lineage = UUID()
  private let installed = UUID()
  private let fileID = UUID()

  private var disk: VaultDisk!
  private var state: URL!
  private var account: String!
  private var library: Library!

  private var old: SyncRevision { SyncRevision(fileID: fileID, path: path, bytes: before) }
  private var new: SyncRevision!

  private func string(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

  private func opened() async throws {
    let replica = try edit(
      state: liveSeed(body: string(before)).bytes, body: string(after), name: "")
    new = SyncRevision(
      fileID: fileID, path: path, bytes: after,
      document: SyncDocument(lineage: lineage, state: replica.bytes))
    disk = try temporaryVault()
    state = try temporaryVault().root
    try disk.create(path, data: before)
    try disk.create("Other.md", data: before)
    account = try SyncIdentity.account(disk.root)
    library = Library()
    library.open(disk.root, select: path)
    for _ in 0..<500 where library.loading { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(library.selection, path)
  }

  /// Another device's edit to `name` lands on disk and is announced to every window.
  private func install(_ name: String? = nil) throws {
    let name = name ?? path
    try disk.file(name).replace(after, expecting: before)
    let plan = SyncPlan(
      parent: lineage, target: installed, local: [name: before],
      result: [SyncRevision(fileID: fileID, path: name, bytes: after)], changes: [name],
      warnings: [])
    let preview = SyncPreview(
      plan: plan, history: [], queued: 0, notices: [], access: .editor, needsBaseline: true,
      liveSafe: true)
    library.didInstallSync(disk.root, folder: "", preview: preview, applied: plan)
  }

  private func session(_ file: SyncRevision, version: UUID, access: PrivateSync.Access = .editor)
    throws -> LiveSync
  {
    try LiveSync(
      pair: pair, privateAccess: access, version: version, file: file, state: state, name: "Me")
  }

  private func reconcile(
    _ live: LiveSync, _ gate: Library.LiveEditorGate, _ text: Data, original: Data? = nil
  ) throws -> String? {
    try library.reconcile(
      live, gate: gate, text: string(text), selection: NSRange(), original: original ?? text)?.0
  }

  func testSessionWaitsForTheEditorToLoadAnInstalledEdit() async throws {
    try await opened()
    let history = LiveHistory(
      share: pair.share, key: LiveHistory.privateKey(pair), state: state, version: lineage)
    try history.storeCheckpoint(working: liveSeed(body: string(before)), disk: before, for: old)
    try install()
    let gate = library.liveEditorGate(account: account, path: path)
    let live = try session(new, version: installed)

    XCTAssertNil(try reconcile(live, gate, before))
    // The index is current, but the editor has not applied it yet.
    try await library.refreshSyncIndex(disk.root, account: account)
    XCTAssertFalse(library.needsSyncReload(account))
    XCTAssertNil(try reconcile(live, gate, before))

    XCTAssertEqual(try reconcile(live, gate, after), string(after))
    // Nothing was written over the remote edit in the cached document.
    let reopened = try session(new, version: installed)
    XCTAssertEqual(try reopened.reconcile(string(after), selection: NSRange()).0, string(after))
  }

  func testTypingOverStaleTextWaitsUntilAutosaveMergesIt() async throws {
    try await opened()
    library.incomingNote = (path, before, after)
    try install()
    let gate = library.liveEditorGate(account: account, path: path)
    let live = try session(new, version: installed)
    let typed = Data("zero\n".utf8) + before
    var saved: Data?
    library.stageDraft(
      DraftPipeline(), disk: disk, path: path, original: before, text: string(typed)
    ) { data, _, _ in saved = data }
    XCTAssertNil(try reconcile(live, gate, typed, original: before))

    XCTAssertTrue(library.autosave())
    let merged = try XCTUnwrap(saved)
    XCTAssertEqual(string(merged), "zero\none\ntwo\nremote\n")
    XCTAssertEqual(try reconcile(live, gate, merged), string(merged))
  }

  func testViewerWaitsInsteadOfReportingALocalEdit() async throws {
    try await opened()
    try install()
    let gate = library.liveEditorGate(account: account, path: path)
    let live = try session(new, version: installed, access: .viewer)
    XCTAssertNil(try reconcile(live, gate, before))
    XCTAssertEqual(try reconcile(live, gate, after), string(after))
  }

  func testSavedLocalEditStillReachesTheSession() async throws {
    try await opened()
    let local = before + Data("local\n".utf8)
    try disk.file(path).replace(local, expecting: before)
    let gate = library.liveEditorGate(account: account, path: path)
    let live = try session(old, version: lineage)
    XCTAssertEqual(try reconcile(live, gate, local), string(local))
  }

  func testSessionWaitsWhileAnInstallHoldsTheVault() async throws {
    try await opened()
    let gate = library.liveEditorGate(account: account, path: path)
    let live = try session(old, version: lineage)
    let reservation = VaultReservation(account)
    await reservation.acquire()
    defer { reservation.release() }
    XCTAssertNil(try reconcile(live, gate, before))
    reservation.release()
    XCTAssertEqual(try reconcile(live, gate, before), string(before))
  }

  func testRunningSessionRestartsOnlyWhenItsOwnNoteIsReplaced() async throws {
    try await opened()
    let gate = library.liveEditorGate(account: account, path: path)
    let live = try session(old, version: lineage)
    XCTAssertEqual(try reconcile(live, gate, before), string(before))

    // An unrelated install must not hold back typing in this note.
    try install("Other.md")
    let typed = before + Data("typed\n".utf8)
    XCTAssertEqual(try reconcile(live, gate, typed, original: before), string(typed))

    try install()
    XCTAssertThrowsError(try reconcile(live, gate, after)) {
      XCTAssertEqual($0 as? SyncFault, .busy)
    }
  }
}
