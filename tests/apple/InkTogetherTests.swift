import Combine
import CryptoKit
import Darwin
import XCTest

@testable import Cairn

final class InkTogetherTests: XCTestCase {
  private let pair = SyncPair(
    server: URL(string: "http://127.0.0.1:1")!, share: String(repeating: "a", count: 32),
    token: String(repeating: "b", count: 64), key: Data(repeating: 42, count: 32))

  func testReplayUndoCollisionAndUnsupportedEdits() throws {
    let fixture = try InkExperiment.document(InkExperiment.drawing())
    let saved = InkDocument(pages: [.blank(), .blank()])
    var local = saved
    let pen = fixture.pages[0].strokes[0]
    let marker = fixture.pages[0].strokes[1]
    local.pages[1].strokes.append(pen)
    var mine = InkContributions()
    try mine.record(from: saved, to: local, index: 1)
    var peer = saved
    peer.pages[1].strokes.append(marker)
    let both = try mine.applying(to: peer)
    XCTAssertEqual(both.pages[1].strokes, [marker, pen])
    XCTAssertEqual(try mine.applying(to: both), both)
    XCTAssertEqual(mine.step(redo: false)?.page, saved.pages[1].id)
    XCTAssertEqual(try mine.applying(to: both), peer)
    XCTAssertEqual(mine.step(redo: true)?.page, saved.pages[1].id)
    XCTAssertEqual(try mine.applying(to: peer), both)
    var collision = local
    collision.pages[1].strokes[0].transform[4] += 10
    XCTAssertThrowsError(try mine.applying(to: collision))
    XCTAssertThrowsError(try mine.record(from: local, to: collision, index: 1))
    XCTAssertThrowsError(try mine.record(from: local, to: saved, index: 1))
    var edited = local
    edited.pages[0].height += 2
    edited.pages[1].strokes.append(marker)
    XCTAssertThrowsError(try mine.record(from: local, to: edited, index: 1))
  }

  func testConcurrentCanvasGrowthPreservesBothEdges() throws {
    var page = InkDocument.Page.blank(paper: .graph)
    page.infiniteCanvas = true
    let saved = InkDocument(pages: [page])
    var local = saved
    local.pages[0].includeCanvas(CGRect(x: -256, y: -512, width: 512, height: 1024))
    local.pages[0].strokes.append(
      try InkExperiment.document(InkExperiment.drawing()).pages[0].strokes[0])
    var edits = InkContributions()
    try edits.record(from: saved, to: local, index: 0)
    var remote = saved
    remote.pages[0].includeCanvas(CGRect(x: 0, y: 0, width: 2048, height: 2048))
    let combined = try edits.applying(to: remote)
    XCTAssertEqual(combined.pages[0].bounds, local.pages[0].bounds.union(remote.pages[0].bounds))
    XCTAssertEqual(combined.pages[0].paperTemplate, .graph)
    XCTAssertEqual(try edits.applying(to: combined), combined)
    var changed = saved
    changed.pages[0].paperTemplate = .blank
    XCTAssertNil(InkChange.diff(from: saved, to: changed))
  }

  @MainActor func testTransientCursorIsolationAndExpiry() throws {
    let file = UUID()
    let writer = try InkPresence(pair: pair, file: file, name: "  River\n")
    let reader = try InkPresence(pair: pair, file: file, name: "")
    let other = try InkPresence(pair: pair, file: UUID(), name: "")
    let pages: [InkDocument.Page] = [.blank(), .blank()]
    for i in 0..<5000 {
      writer.move(CGPoint(x: i % 300, y: i % 400), on: pages[0], marker: true)
    }
    var moving = writer.local
    moving.sequence = 1
    XCTAssertEqual(moving.name, "River")
    XCTAssertLessThanOrEqual(moving.points.count, 96)
    XCTAssertEqual(moving.points.last, CGPoint(x: 199, y: 199))
    let first = try writer.seal(moving)
    XCTAssertLessThanOrEqual(first.utf8.count, 8192)
    var bad = try XCTUnwrap(Data(base64Encoded: first))
    bad[30] ^= 1
    reader.receive([bad.base64EncodedString()], pages: pages)
    writer.receive([first], pages: pages)
    other.receive([first], pages: pages)
    XCTAssertTrue(reader.peers.isEmpty && writer.peers.isEmpty && other.peers.isEmpty)
    let now = ContinuousClock.now
    reader.receive([first], pages: pages, now: now)
    XCTAssertEqual(reader.peers, [moving])
    writer.lift()
    XCTAssertEqual(writer.local.points.count, 1)
    XCTAssertFalse(writer.local.drawing)
    writer.move(CGPoint(x: 88, y: 99), on: pages[1], marker: false, contact: false)
    var hover = writer.local
    hover.sequence = 4
    let newest = try writer.seal(hover)
    reader.receive([newest, first], pages: pages, now: now)
    XCTAssertEqual(reader.peers, [hover])
    var invalid = hover
    invalid.sequence = 5
    invalid.points = [CGPoint(x: -1, y: 20)]
    reader.receive([try writer.seal(invalid)], pages: pages, now: now)
    XCTAssertEqual(reader.peers, [hover])
    reader.receive([newest], pages: pages, now: now.advanced(by: .seconds(3)))
    XCTAssertTrue(try XCTUnwrap(reader.peers.first).points.isEmpty)
    reader.expire(now: now.advanced(by: .seconds(10)))
    XCTAssertTrue(reader.peers.isEmpty)
    writer.lift(cancelled: true)
    XCTAssertTrue(writer.local.points.isEmpty)
  }

  @MainActor func testFinishedStrokePreviewsBridgeTheCommit() throws {
    let points = [CGPoint(x: 1, y: 2), CGPoint(x: 1.125, y: 2.5), CGPoint(x: 900, y: -50)]
    let encoded = InkStrokePreview.encode(points)
    XCTAssertEqual(encoded.count, 16)
    XCTAssertEqual(
      InkStrokePreview(id: "a", page: "p", marker: false, rgba: [0, 0, 0, 255], width: 2,
        points: encoded).decoded(), points)

    let file = UUID()
    let writer = try InkPresence(pair: pair, file: file, name: "Writer")
    let reader = try InkPresence(pair: pair, file: file, name: "Reader")
    let fixture = try InkExperiment.document(InkExperiment.drawing()).pages[0].strokes
    let saved = InkDocument(pages: [.blank()])
    let page = saved.pages[0]
    var first = saved
    first.pages[0].strokes.append(fixture[0])
    let v1 = UUID()
    writer.reconcile(current: saved, installed: saved, version: v1)
    reader.reconcile(current: saved, installed: saved, version: v1)
    writer.move(CGPoint(x: 5, y: 5), on: page, marker: false, contact: false)
    var commits = 0
    reader.onRemoteCommit = { commits += 1 }
    var sequence = 0
    func send() throws {
      sequence += 1
      var packet = writer.local
      packet.sequence = sequence
      reader.receive([try writer.sealFitting(packet)], pages: saved.pages)
    }

    writer.share([fixture[0]], page: page.id)
    writer.reconcile(current: first, installed: saved, version: v1)
    XCTAssertEqual(writer.local.strokes?.map(\.id), [fixture[0].id])
    try send()
    XCTAssertEqual(reader.previews.map(\.id), [fixture[0].id])
    XCTAssertNil(reader.peers.first?.strokes)
    XCTAssertEqual(commits, 0)

    // The writer's commit drops the preview from its packet before this
    // reader has fetched it. The ink stays until the reader installs it.
    let v2 = UUID()
    writer.reconcile(current: first, installed: first, version: v2)
    XCTAssertNil(writer.local.strokes)
    try send()
    XCTAssertEqual(commits, 1)
    XCTAssertEqual(reader.previews.map(\.id), [fixture[0].id])
    // A slow fetch keeps the ink. Only the safety limit retires it unseen.
    reader.expire(now: .now + .seconds(5))
    XCTAssertEqual(reader.previews.map(\.id), [fixture[0].id])
    reader.reconcile(current: first, installed: first, version: v2)
    XCTAssertTrue(reader.previews.isEmpty)

    // A preview trimmed from a full packet is not an undo. The ink stays.
    writer.share([fixture[1]], page: page.id)
    try send()
    XCTAssertEqual(reader.previews.map(\.id), [fixture[1].id])
    XCTAssertTrue(reader.previews[0].marker)
    sequence += 1
    var trimmed = writer.local
    trimmed.sequence = sequence
    trimmed.strokes = nil
    reader.receive([try writer.seal(trimmed)], pages: saved.pages)
    XCTAssertEqual(reader.previews.map(\.id), [fixture[1].id])

    // An undone, never committed stroke disappears as soon as the undo arrives.
    writer.reconcile(current: first, installed: first, version: v2)
    XCTAssertEqual(writer.local.undone, [fixture[1].id])
    try send()
    XCTAssertTrue(reader.previews.isEmpty)
    XCTAssertEqual(commits, 1)

    // Force packet trimming and check the suffix actually delivered to the reader.
    let strokes = (0..<20).map { i in
      var stroke = fixture[0]
      stroke.id = "busy-\(i)"
      return stroke
    }
    writer.share(strokes, page: page.id)
    XCTAssertEqual(writer.local.strokes?.map(\.id), strokes.suffix(16).map(\.id))
    for i in 0..<96 { writer.move(CGPoint(x: i, y: i), on: page, marker: false) }
    var busy = writer.local
    busy.sequence = sequence + 1
    let packet = try writer.sealFitting(busy)
    XCTAssertLessThanOrEqual(packet.utf8.count, 8192)
    reader.receive([packet], pages: saved.pages)
    let received = reader.previews.map(\.id)
    XCTAssertFalse(received.isEmpty)
    XCTAssertLessThan(received.count, 16)
    XCTAssertEqual(received, strokes.suffix(received.count).map(\.id))
    busy.strokes = Array(try XCTUnwrap(busy.strokes).suffix(received.count + 1))
    XCTAssertThrowsError(try writer.seal(busy)) { XCTAssertEqual($0 as? SyncFault, .tooLarge) }
  }

  @MainActor func testTruncatedNameSurvivesPeerValidation() throws {
    let file = UUID()
    let prefix = String(repeating: "a", count: 23)
    let writer = try InkPresence(pair: pair, file: file, name: prefix + " Smith")
    let reader = try InkPresence(pair: pair, file: file, name: "")
    let page = InkDocument.Page.blank()
    writer.move(.zero, on: page, marker: false)
    var packet = writer.local
    packet.sequence = 1
    XCTAssertEqual(packet.name, prefix)
    reader.receive([try writer.seal(packet)], pages: [page])
    XCTAssertEqual(reader.peers, [packet])
  }

  private func drawingVault(_ pair: SyncPair) throws -> (URL, VaultDisk, VaultSync) {
    let root = try temporaryVault().root
    let folder = root.appending(path: "Vault")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let disk = VaultDisk(root: folder, recoveryRoot: root.appending(path: "drafts"))
    let engine = try VaultSync(
      root: folder, scope: "", pair: pair, storage: root.appending(path: "sync"))
    return (root, disk, engine)
  }

  @MainActor func testSessionRedoRestoresUncommittedPreviews() throws {
    let (_, disk, engine) = try drawingVault(pair)
    let saved = InkDocument(pages: [.blank()])
    let initial = VaultSync.Drawing(
      path: "Shared.cairnink", file: UUID(), version: UUID(), bytes: try saved.encoded(),
      document: saved)
    let shared = try InkTogether(
      engine: engine, installed: initial, generation: SavedPair.generation, pair: pair)
    let session = InkSession(
      disk: disk, path: initial.path, bytes: initial.bytes, document: saved, index: 0,
      together: shared)
    let writer = shared.presence
    let reader = try InkPresence(pair: pair, file: initial.file, name: "Reader")
    writer.move(.zero, on: saved.pages[0], marker: false, contact: false)
    func send(_ sequence: Int) throws {
      var packet = writer.local
      packet.sequence = sequence
      reader.receive([try writer.sealFitting(packet)], pages: saved.pages)
    }

    let strokes = try InkExperiment.document(InkExperiment.drawing()).pages[0].strokes
    XCTAssertTrue(session.edit { $0.page.strokes.append(contentsOf: strokes) })
    try send(1)
    XCTAssertEqual(reader.previews.map(\.id), strokes.map(\.id))
    session.undo()
    try send(2)
    XCTAssertTrue(reader.previews.isEmpty)
    session.redo()
    XCTAssertNil(writer.local.undone)
    try send(3)
    XCTAssertEqual(reader.previews.map(\.id), strokes.map(\.id))

    let committed = session.current.document
    shared.installed = VaultSync.Drawing(
      path: initial.path, file: initial.file, version: UUID(), bytes: try committed.encoded(),
      document: committed)
    writer.reconcile(current: committed, installed: committed, version: shared.installed.version)
    session.undo()
    session.redo()
    XCTAssertEqual(session.current.document, committed)
    XCTAssertNil(writer.local.strokes)
  }

  @MainActor func testJoinWaitReasonsAndCancellation() async throws {
    let entry = SavedPair(pair: pair, folder: "", live: true)
    let root = try temporaryVault().root
    let vault = root.appending(path: "Vault")
    try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
    let account = try SyncIdentity.account(vault)
    let path = "Shared.cairnink"
    XCTAssertThrowsError(try InkReader.readyToJoin(.background)) { error in
      XCTAssertTrue(error is CancellationError)
    }
    do {
      _ = try await InkTogether.join(root: vault, path: path, entry: entry, timeout: .zero) { nil }
      XCTFail("Joined without loaded bytes")
    } catch InkTogether.JoinError.readerLoading {}
    Library.pollingVaults.insert(account)
    defer { Library.pollingVaults.remove(account) }
    do {
      _ = try await InkTogether.join(root: vault, path: path, entry: entry, timeout: .zero) {
        XCTFail("Read during an active poll")
        return nil
      }
      XCTFail("Joined during an active poll")
    } catch SyncFault.busy {}
    XCTAssertTrue(Library.pollingVaults.contains(account))
    Library.pollingVaults.remove(account)

    // Cancel after the reader supplies bytes. Even a failing disk check must
    // surface as cancellation and release the reservation.
    let cancelled = Task { @MainActor in
      _ = try await InkTogether.join(
        root: vault, path: path, entry: entry, storage: root.appending(path: "sync")
      ) {
        withUnsafeCurrentTask { $0?.cancel() }
        return Data()
      }
    }
    do {
      try await cancelled.value
      XCTFail("Cancelled join succeeded")
    } catch is CancellationError {}
    XCTAssertFalse(Library.pollingVaults.contains(account))
  }

  @MainActor func testDrawTogether() async throws {
    let env = ProcessInfo.processInfo.environment
    let config = (env["CAIRN_TEST_PAIR"] ?? "").components(separatedBy: ":")
    let ink = (env["CAIRN_INK_PAIR"] ?? "").components(separatedBy: ":")
    guard config.count >= 4, ink.count >= 2 else { throw XCTSkip("Use scripts/roundtrip.sh") }
    let pair = SyncPair(
      server: try XCTUnwrap(URL(string: "http://127.0.0.1:" + config[0])),
      share: ink[0], token: ink[1], key: Data(SHA256.hash(data: Data(config[3].utf8))))
    let (root, disk, engine) = try drawingVault(pair)
    let folder = disk.root
    let path = "Shared.cairnink"
    let url = folder.appending(path: path)
    let other = folder.appending(path: "Other.md")
    let deadline = ContinuousClock.now.advanced(by: .seconds(75))
    #if os(macOS)
      try disk.createInk(path)
      try Data("baseline".utf8).write(to: other)
      try await engine.apply(engine.preview().plan)
    #else
      while ContinuousClock.now < deadline {
        let preview = try await engine.preview()
        if preview.plan.output[path] != nil, !preview.plan.uploads {
          try await engine.apply(preview.plan)
          break
        }
        try await Task.sleep(for: .milliseconds(100))
      }
    #endif
    let readers = [root.appending(path: "A"), root.appending(path: "B")]
    // Two readers have the saved drawing open before anyone writes.
    for reader in readers {
      let vault = reader.appending(path: "Vault")
      try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
      let client = try VaultSync(
        root: vault, scope: "", pair: pair, storage: reader.appending(path: "sync"))
      try await client.apply(client.preview().plan)
    }
    let bytes = try Data(contentsOf: url)
    let initial = try await engine.joinDrawing(path: path, bytes: bytes)
    let shared = try InkTogether(
      engine: engine, installed: initial, generation: SavedPair.generation, pair: pair)
    let presence = shared.presence
    let page = initial.document.pages[0]
    presence.move(CGPoint(x: 17, y: 23), on: page, marker: true)
    while presence.peers.isEmpty && ContinuousClock.now < deadline {
      try await presence.tick(page: page, pages: initial.document.pages)
      try await Task.sleep(for: .milliseconds(60))
    }
    let remote = try XCTUnwrap(presence.peers.first)
    XCTAssertTrue(remote.drawing && remote.marker)
    XCTAssertEqual(remote.points, [CGPoint(x: 17, y: 23)])
    XCTAssertNotEqual(remote.id, presence.local.id)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    let session = InkSession(
      disk: disk, path: path, bytes: bytes, document: initial.document,
      index: 0, together: shared)
    XCTAssertNil(session.startPreview(refreshEvery: 3))
    XCTAssertThrowsError(try session.discard())
    let samples = try InkExperiment.document(InkExperiment.drawing()).pages[0].strokes
    func draw(_ name: String, marker: Bool = false) {
      var item = samples[marker ? 1 : 0]
      item.id = name
      XCTAssertTrue(session.edit { $0.page.strokes.append(item) })
    }
    func ids() -> [String] { session.current.page.strokes.map(\.id) }
    func awaitStrokes(_ expected: Set<String>) async throws {
      while ContinuousClock.now < deadline {
        do { try await session.exchangeTogether() } catch SyncFault.busy {}
        if !session.dirty && Set(ids()) == expected && ids().count == expected.count { return }
        try await Task.sleep(for: .milliseconds(80))
      }
      XCTFail("Did not converge. Got \(ids()), expected \(expected)")
      throw SyncFault.historyChanged
    }
    #if os(macOS)
      try Data("local only".utf8).write(to: other)
      draw("mac")
      // Start the foreground loop while Done owns the canvas. Cancel the
      // final exchange at its first checkpoint to simulate an interrupted close.
      var loop: Task<Void, Never>?
      session.prepareCanvas = {
        session.prepareCanvas = nil
        loop = Task { await session.runTogether() }
        withUnsafeCurrentTask { $0?.cancel() }
      }
      let close = Task { try await session.finishTogether() }
      do {
        try await close.value
        XCTFail("Interrupted close succeeded")
      } catch is CancellationError {}
      XCTAssertFalse(session.closingTogether)
      let active = try XCTUnwrap(loop)
      defer { active.cancel() }
      while session.dirty || !ids().contains("ready") {
        guard ContinuousClock.now < deadline else { throw SyncFault.historyChanged }
        try await Task.sleep(for: .milliseconds(50))
      }
      active.cancel()
      await active.value
      XCTAssertEqual(Set(ids()), ["mac", "ipad", "ready"])

      // Undo after the exchange captures its contribution list, before its
      // network response. Inspect recovery before canvas integration can repair it.
      draw("transient")
      let subscription = session.$previewStatus.filter { $0 == "Sharing changes…" }.prefix(1)
        .sink { _ in
          Task { @MainActor in session.undo() }
        }
      defer { subscription.cancel() }
      var inspected = false
      session.prepareCanvas = {
        session.prepareCanvas = nil
        let published = try Data(contentsOf: url)
        XCTAssertTrue(
          try InkDocument.read(published).pages[0].strokes.contains { $0.id == "transient" })
        XCTAssertFalse(ids().contains("transient"))
        let draft = try XCTUnwrap(VaultIndex(disk).drafts.first)
        XCTAssertEqual(draft.base, VaultDisk.digest(published))
        let recovered = try InkDocument.read(Data(draft.body.utf8))
        XCTAssertEqual(recovered, session.current.document)
        inspected = true
      }
      try await session.exchangeTogether()
      XCTAssertTrue(inspected)
      try await awaitStrokes(["mac", "ipad", "ready"])

      // Fail the real baseline write after the file swap. Restore the previous
      // baseline, then verify retry recognizes the installed bytes and never
      // applies the same replacement twice.
      let baseline = try SyncFileAction.directory(
        root: folder, scope: "", pair: pair, storage: root.appending(path: "sync")
      ).appending(path: pair.share).appending(path: "applied.json")
      let oldBase = try Data(contentsOf: baseline)
      draw("retry")
      try session.flush()
      do {
        _ = try await engine.exchangeDrawing(shared.installed, changes: shared.contributions) {
          _, _, _ in throw CocoaError(.fileWriteOutOfSpace)
        }
        XCTFail("File write unexpectedly succeeded")
      } catch is VaultSync.DrawingWriteFailure {}
      XCTAssertEqual(try Data(contentsOf: url), shared.installed.bytes)
      XCTAssertEqual(try Data(contentsOf: baseline), oldBase)
      XCTAssertEqual(try VaultIndex(disk).drafts.count, 1)
      do {
        _ = try await engine.exchangeDrawing(shared.installed, changes: shared.contributions) {
          next, file, prior in
          try file.replace(next.bytes, expecting: prior)
          try FileManager.default.removeItem(at: baseline)
          try FileManager.default.createDirectory(at: baseline, withIntermediateDirectories: false)
        }
        XCTFail("Baseline write unexpectedly succeeded")
      } catch is VaultSync.DrawingWriteFailure {}
      try FileManager.default.removeItem(at: baseline)
      try oldBase.write(to: baseline)
      let installed = try Data(contentsOf: url)
      let committed = try await engine.liveBase(path: path)
      XCTAssertNil(committed)
      try bytes.write(to: url)
      do {
        try await session.exchangeTogether()
        XCTFail("Retry overwrote an unrelated file")
      } catch NoteError.changed {}
      XCTAssertEqual(try Data(contentsOf: url), bytes)
      try installed.write(to: url)
      try await session.exchangeTogether()
      XCTAssertFalse(session.dirty)
      XCTAssertEqual(ids().filter { $0 == "retry" }.count, 1)
      let repaired = try await engine.liveBase(path: path)
      XCTAssertEqual(repaired?.1.bytes, installed)
      session.undo()
      try await awaitStrokes(["mac", "ipad", "ready"])
      session.undo()
      XCTAssertFalse(session.canUndo)
      XCTAssertFalse(ids().contains("mac"))
      try await awaitStrokes(["ipad", "ready", "ack"])
      session.redo()
    #else
      draw("ipad", marker: true)
      // Interrupt integration after the file swap. Restarting the vault
      // index must not present a recovered copy of already installed strokes.
      var interrupted = false
      session.prepareCanvas = {
        guard
          shared.awaitingCanvas?.document.pages[0].strokes.contains(where: { $0.id == "mac" })
            == true
        else { return }
        session.prepareCanvas = nil
        XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
        draw("ready")
        try session.flush()
        interrupted = true
        withUnsafeCurrentTask { $0?.cancel() }
        throw VaultIssue("Gesture in progress")
      }
      let integration = Task {
        while !interrupted && ContinuousClock.now < deadline {
          do { try await session.exchangeTogether() } catch SyncFault.busy {}
          try await Task.sleep(for: .milliseconds(50))
        }
      }
      do {
        try await integration.value
        XCTFail("Did not interrupt canvas integration")
      } catch is CancellationError {}
      let draft = try XCTUnwrap(VaultIndex(disk).drafts.first)
      let installed = try Data(contentsOf: url)
      XCTAssertEqual(draft.base, VaultDisk.digest(installed))
      let recovered = try InkDocument.read(Data(draft.body.utf8))
      XCTAssertEqual(Set(recovered.pages[0].strokes.map(\.id)), ["mac", "ipad", "ready"])
      try await awaitStrokes(["ipad", "ready"])
      draw("ack")
    #endif
    try await awaitStrokes(["mac", "ipad", "ready", "ack"])
    XCTAssertEqual(ids(), ["ipad", "ready", "ack", "mac"])
    XCTAssertNotNil(session.current.page.strokes.first?.mask)
    XCTAssertEqual(try InkDocument.read(Data(contentsOf: url)), session.current.document)
    XCTAssertFalse(session.dirty)
    XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
    let final = try await engine.liveBase(path: path)
    XCTAssertEqual(final?.1.bytes, try Data(contentsOf: url))
    #if os(macOS)
      XCTAssertEqual(try Data(contentsOf: other), Data("local only".utf8))
    #else
      XCTAssertEqual(try Data(contentsOf: other), Data("baseline".utf8))
    #endif
    try await session.finishTogether()
    // Join after several remote commits, while one reader is polling and
    // the other has a different window holding its sync lock.
    let first = readers[0].appending(path: "Vault")
    let second = readers[1].appending(path: "Vault")
    let account = try SyncIdentity.account(first)
    Library.pollingVaults.insert(account)
    defer { Library.pollingVaults.remove(account) }
    let lock = try SyncFileAction.directory(
      root: second, scope: "", pair: pair, storage: readers[1].appending(path: "sync")
    ).appending(path: pair.share).appending(path: "sync.lock")
    let fd = Darwin.open(lock.path, O_RDWR)
    XCTAssertGreaterThanOrEqual(fd, 0)
    defer { Darwin.close(fd) }
    XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
    let joins = readers.map { reader in
      Task { @MainActor in
        let vault = reader.appending(path: "Vault")
        var reads = 0
        let shared = try await InkTogether.join(
          root: vault, path: path, entry: SavedPair(pair: pair, folder: "", live: true),
          storage: reader.appending(path: "sync")
        ) {
          reads += 1
          // The second reader is briefly inactive, then resumes joining.
          if vault == second && reads == 1 {
            XCTAssertFalse(try InkReader.readyToJoin(.inactive))
            return nil
          }
          guard try InkReader.readyToJoin(.active) else { return nil }
          // The first reader starts reloading while its first join is in flight.
          if vault == first && reads == 2 { return nil }
          return try Data(contentsOf: vault.appending(path: path))
        }
        if vault == first { XCTAssertGreaterThanOrEqual(reads, 4) }
        return try await shared.engine.exchangeDrawing(shared.installed, changes: nil)
      }
    }
    try await Task.sleep(for: .milliseconds(250))
    Library.pollingVaults.remove(account)
    XCTAssertEqual(flock(fd, LOCK_UN), 0)
    for join in joins {
      let received = try await join.value
      XCTAssertEqual(received.document, session.current.document)
    }

    // A stale reader must not replace the installed drawing. A locally
    // modified drawing must stay untouched even if the reader matches it.
    let file = first.appending(path: path)
    let saved = try Data(contentsOf: file)
    let entry = SavedPair(pair: pair, folder: "", live: true)
    let storage = readers[0].appending(path: "sync")
    do {
      _ = try await InkTogether.join(root: first, path: path, entry: entry, storage: storage) { bytes }
      XCTFail("Joined with stale reader bytes")
    } catch NoteError.changed {}
    XCTAssertEqual(try Data(contentsOf: file), saved)
    try bytes.write(to: file)
    do {
      _ = try await InkTogether.join(root: first, path: path, entry: entry, storage: storage) { bytes }
      XCTFail("Joined with unpublished local changes")
    } catch is VaultIssue {}
    XCTAssertEqual(try Data(contentsOf: file), bytes)
    XCTAssertFalse(Library.pollingVaults.contains(account))

    // An outside edit must win the disk comparison even if another stroke
    // would otherwise be valid.
    try bytes.write(to: url)
    do {
      _ = try await engine.exchangeDrawing(shared.installed, changes: shared.contributions)
      XCTFail("Overwrote external edit")
    } catch NoteError.changed {}
    XCTAssertEqual(try Data(contentsOf: url), bytes)
  }

  #if os(macOS)
    /// A save skips its leading pull when this device last confirmed the head.
    /// A commit it has not heard about must still reject that save, and the
    /// retry must rebase onto it without losing or duplicating strokes. Mac
    /// only: it uses its own drawing share so the iOS run cannot interfere.
    @MainActor func testSaveFromStaleBaseRebases() async throws {
      let env = ProcessInfo.processInfo.environment
      let config = (env["CAIRN_TEST_PAIR"] ?? "").components(separatedBy: ":")
      let ink = (env["CAIRN_INK_PAIR"] ?? "").components(separatedBy: ":")
      guard config.count >= 4, ink.count >= 4 else { throw XCTSkip("Use scripts/roundtrip.sh") }
      let pair = SyncPair(
        server: try XCTUnwrap(URL(string: "http://127.0.0.1:" + config[0])),
        share: ink[2], token: ink[3], key: Data(SHA256.hash(data: Data(config[3].utf8))))
      let path = "Stale.cairnink"
      let (_, writerDisk, writerEngine) = try drawingVault(pair)
      try writerDisk.createInk(path)
      try await writerEngine.apply(writerEngine.preview().plan)
      let (_, peerDisk, peerEngine) = try drawingVault(pair)
      try await peerEngine.apply(peerEngine.preview().plan)

      func session(_ disk: VaultDisk, _ engine: VaultSync) async throws -> InkSession {
        let bytes = try Data(contentsOf: disk.root.appending(path: path))
        let installed = try await engine.joinDrawing(path: path, bytes: bytes)
        let shared = try InkTogether(
          engine: engine, installed: installed, generation: SavedPair.generation, pair: pair)
        return InkSession(
          disk: disk, path: path, bytes: bytes, document: installed.document,
          index: 0, together: shared)
      }
      let sample = try InkExperiment.document(InkExperiment.drawing()).pages[0].strokes[0]
      func draw(_ name: String, in session: InkSession) {
        var item = sample
        item.id = name
        XCTAssertTrue(session.edit { $0.page.strokes.append(item) })
      }
      func ids(_ session: InkSession) -> Set<String> {
        Set(session.current.page.strokes.map(\.id))
      }
      let writer = try await session(writerDisk, writerEngine)
      let peer = try await session(peerDisk, peerEngine)

      // The writer's own save leaves it sure of the head.
      draw("w1", in: writer)
      try await writer.exchangeTogether()
      XCTAssertFalse(writer.dirty)

      // The peer commits without announcing it to the writer.
      try await peer.exchangeTogether()
      XCTAssertEqual(ids(peer), ["w1"])
      draw("p1", in: peer)
      try await peer.exchangeTogether()
      XCTAssertFalse(peer.dirty)

      // The writer's next save starts from the old head and is rejected.
      draw("w2", in: writer)
      do {
        try await writer.exchangeTogether()
        XCTFail("Saved over a commit the writer had not seen")
      } catch SyncFault.busy {}
      XCTAssertTrue(writer.dirty)

      // The retry refreshes, rebases and publishes each stroke once.
      try await writer.exchangeTogether()
      XCTAssertFalse(writer.dirty)
      XCTAssertEqual(ids(writer), ["w1", "p1", "w2"])
      XCTAssertEqual(writer.current.page.strokes.count, 3)
      try await peer.exchangeTogether()
      XCTAssertEqual(peer.current.document, writer.current.document)
      XCTAssertEqual(
        try Data(contentsOf: writerDisk.root.appending(path: path)),
        try Data(contentsOf: peerDisk.root.appending(path: path)))
    }
  #endif
}
