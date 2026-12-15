import PencilKit
import XCTest

@testable import Cairn

final class InkAuthoringTests: XCTestCase {
  private let path = "Field notes/Trail #1.cairnink"

  private func vault() throws -> VaultDisk {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let disk = VaultDisk(root: root, recoveryRoot: root.appending(path: ".recovery"))
    try disk.createInk(path)
    return disk
  }

  @MainActor private func editor(_ disk: VaultDisk, draft: Draft? = nil) throws -> InkSession {
    let bytes = try draft.map { Data($0.body.utf8) } ?? disk.file(path).read()
    return InkSession(
      disk: disk, path: path, bytes: bytes, document: try InkDocument.read(bytes), index: 0,
      draft: draft)
  }

  @MainActor func testCreateUndoSaveAndFollow() async throws {
    let disk = try vault()
    XCTAssertEqual(try VaultDisk.inkPath(" Field notes/Trail #1 "), path)
    XCTAssertThrowsError(try disk.createInk(path))
    XCTAssertThrowsError(try disk.createInk("../Unsafe.cairnink"))
    let session = try editor(disk)
    let strokes = try InkExperiment.document(InkExperiment.drawing()).pages[0].strokes
    session.edit { $0.page.strokes = strokes }
    session.edit {
      $0.page.boxes = [
        .init(id: "b", text: "Lake", x: 20, y: 30, width: 120, height: 40, fontSize: 20)
      ]
    }
    session.edit(coalesce: true) { $0.page.boxes[0].text = "Lake shore" }
    session.undo()
    XCTAssertTrue(session.current.page.boxes.isEmpty)
    XCTAssertEqual(session.current.page.strokes, strokes)
    session.redo()
    session.edit(resetCanvas: true) { state in
      state.document.pages.append(.blank())
      state.index = 1
      state.page.pins.append(.init(id: "p", x: 45, y: 60))
    }
    session.undo()
    XCTAssertEqual(session.current.index, 0)
    session.redo()
    XCTAssertEqual(session.current.index, 1)
    let target = try await session.save()
    XCTAssertEqual(target, path)
    XCTAssertFalse(session.dirty)
    let link = InkLink.wiki(target, fragment: "^p")
    try disk.create("Trips/Log.md", data: Data(link.utf8))
    let index = try VaultIndex(disk)
    XCTAssertEqual(index.search("content:shore"), [path])
    XCTAssertEqual(index.backlinks(path), ["Trips/Log.md"])
    XCTAssertTrue(index.drafts.isEmpty)
    let reopened = try editor(disk)
    XCTAssertEqual(reopened.current.document, session.current.document)
    XCTAssertEqual(
      reopened.current.document.location(noteLinks(source: link).first?.fragment),
      InkLocation(page: 1, point: CGPoint(x: 45, y: 60)))
  }

  @MainActor func testCheckpointThenConflictPreservesBoth() async throws {
    let disk = try vault()
    let original = try disk.file(path).read()
    let session = try editor(disk)
    session.edit { $0.page.pins.append(.init(id: "here", x: 70, y: 99)) }
    try session.flush()
    let external = try InkDocument(pages: [.blank()]).encoded()
    try disk.file(path).replace(external, expecting: original)
    let index = try VaultIndex(disk)
    let draft = try XCTUnwrap(index.drafts.first)
    XCTAssertEqual(try disk.file(path).read(), external)
    let recovered = try editor(disk, draft: draft)
    XCTAssertTrue(recovered.dirty)
    let copy = try await recovered.save()
    XCTAssertNotEqual(copy, path)
    XCTAssertTrue(copy.hasSuffix(".cairnink"))
    XCTAssertEqual(try disk.file(path).read(), external)
    XCTAssertEqual(try InkDocument.read(disk.file(copy).read()), session.current.document)
    XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
  }

  @MainActor func testDiscardCancelsPendingDraft() async throws {
    let disk = try vault()
    let session = try editor(disk)
    session.edit { $0.page.pins.append(.init(id: "pending", x: 10, y: 20)) }
    try session.flush()
    session.edit { $0.page.pins[0].x = 100 }
    try session.discard()
    try await Task.sleep(for: .milliseconds(450))
    XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
    XCTAssertTrue(try editor(disk).current.page.pins.isEmpty)
  }

  func testMarkerOpacityRange() throws {
    var document = try InkExperiment.document(InkExperiment.drawing())
    let original = try document.encoded()
    for value in [1.4999923704890517, 2] {
      document.pages[0].strokes[1].points[0].opacity = value
      let saved = try writeInk(original: original, edited: document.encoded())
      let stroke = try InkDocument.read(saved).pages[0].strokes[1]
      XCTAssertEqual(stroke.points[0].opacity, value)
      XCTAssertEqual(try stroke.pencilStroke().path[0].opacity, value, accuracy: 0.0001)
    }
    document.pages[0].strokes[1].points[0].opacity = 2.01
    XCTAssertThrowsError(try document.encoded())
  }

  func testViewerCannotAuthor() {
    let pair = SyncPair(
      server: URL(string: "https://example.org")!, share: "test", token: "test", key: Data(),
      folderOnly: true)
    let scope = SavedPair(pair: pair, folder: "Trips")
    XCTAssertThrowsError(try scope.checkInkRole("viewer"))
    XCTAssertThrowsError(try scope.checkInkRole(nil))
    XCTAssertNoThrow(try scope.checkInkRole("editor"))
  }

  #if os(iOS)
    func testLassoTransformAndErasePreserveIDs() throws {
      let old = InkExperiment.drawing()
      let records = try InkExperiment.document(old).pages[0].strokes
      var strokes = old.strokes
      strokes[0].transform = CGAffineTransform(translationX: 15, y: 10)
      strokes.remove(at: 1)
      let changed = try InkDocument.Stroke.reconcile(
        PKDrawing(strokes: strokes), previous: old, records: records)
      XCTAssertEqual(changed.map(\.id), ["s0", "s2"])
      XCTAssertEqual(changed[0].transform, [1, 0, 0, 1, 15, 10])
      XCTAssertEqual(changed[1], records[2])
    }
  #endif

  @MainActor func testRejectedEditsLeaveDraftAndUndoIntact() async throws {
    let disk = try vault()
    let session = try editor(disk)
    let stroke = try InkExperiment.document(InkExperiment.drawing()).pages[0].strokes[0]
    let box = InkDocument.Box(
      id: "label", text: "before", x: 0, y: 0, width: 100, height: 40, fontSize: 14)
    session.edit {
      $0.page.boxes = [box]
      $0.page.strokes = [stroke]
    }
    try session.flush()
    let prior = session.current.document
    XCTAssertFalse(session.updateBox("label") { $0.text = String(repeating: "🌲", count: 16385) })
    XCTAssertFalse(session.edit { $0.page.strokes[0].transform[0] = 65 })
    XCTAssertFalse(session.edit { $0.page.strokes[0].points[0].force = 65 })
    XCTAssertFalse(session.edit { $0.page.strokes[0].mask = [.close] })
    XCTAssertFalse(session.edit { $0.page.strokes[0].id = "bad id" })
    XCTAssertFalse(
      session.edit { state in
        state.page.boxes = (0...1024).map { i in
          var b = box
          b.id = "b-\(i)"
          return b
        }
      })
    XCTAssertFalse(
      session.edit { state in
        state.page.pins = (0...4096).map { .init(id: "p-\($0)", x: 0, y: 0) }
      })
    XCTAssertEqual(session.current.document, prior)
    let draft = try XCTUnwrap(VaultIndex(disk).drafts.first)
    XCTAssertTrue(try editor(disk, draft: draft).recovered)
    XCTAssertEqual(try editor(disk, draft: draft).current.document, prior)
    session.undo()
    XCTAssertTrue(session.current.page.boxes.isEmpty)
    session.redo()
    session.removeBox("label")
    XCTAssertFalse(session.updateBox("label") { $0.text = "late callback" })
    XCTAssertTrue(session.current.page.boxes.isEmpty)
    session.prepareCanvas = { throw InkError.invalid }
    do {
      _ = try await session.save()
      XCTFail("Should defer saving active input")
    } catch { XCTAssertTrue(session.dirty) }
    session.prepareCanvas = nil
    _ = try await session.save()
    XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
  }

  @MainActor func testAbandonEmptyBoxAndSizeBudget() throws {
    let disk = try vault()
    let session = try editor(disk)
    let box = InkDocument.Box(
      id: "b", text: "scratch", x: 0, y: 0, width: 40, height: 20, fontSize: 12)
    session.edit { $0.page.boxes.append(box) }
    try session.flush()
    session.updateBox(box.id, coalesce: true) { $0.text = "" }
    session.abandonEmptyBox(box.id, previouslyDirty: false)
    XCTAssertFalse(session.dirty)
    XCTAssertFalse(session.canUndo)
    XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
    let longText = String(repeating: "s", count: 65536)
    func boxes(_ count: Int) -> [InkDocument.Box] {
      (0..<count).map { n in
        var b = box
        b.text = longText
        b.id = "b-\(n)"
        return b
      }
    }
    XCTAssertTrue(session.edit { $0.page.boxes = boxes(48) })
    let bound = try XCTUnwrap(session.current.checkedSizeBound)
    XCTAssertTrue(session.edit { $0.page.pins.append(.init(id: "p", x: 0, y: 0)) })
    let updated = try XCTUnwrap(session.current.checkedSizeBound)
    XCTAssertLessThan(updated - bound, 2048)
    XCTAssertFalse(session.edit { $0.page.boxes = boxes(256) })
    XCTAssertEqual(session.current.page.boxes.count, 48)
    try session.flush()
    XCTAssertEqual(try VaultIndex(disk).drafts.first?.path, path)
    try session.discard()
  }

  func testOverlappingRecognitionTilesHaveOneOwner() {
    var page = InkDocument.Page.blank()
    page.height = 2048
    let tiles = page.recognitionTiles
    XCTAssertEqual(tiles.count, 2)
    let word = CGRect(x: 200, y: 1010, width: 80, height: 36)
    XCTAssertTrue(tiles.allSatisfy { $0.crop.contains(word) })
    let owners = tiles.filter { tile in
      let crop = tile.crop
      return tile.owns(
        CGRect(
          x: (word.minX - crop.minX) / crop.width,
          y: (crop.maxY - word.maxY) / crop.height, width: word.width / crop.width,
          height: word.height / crop.height))
    }
    XCTAssertEqual(owners.count, 1)
    XCTAssertEqual(owners.first?.core.minY, 1024)
  }

  #if os(iOS)
    func testDuplicatedAndSplitStrokes() throws {
      let first = InkExperiment.drawing().strokes[0]
      var second = first
      second.transform = CGAffineTransform(translationX: 30, y: 15)
      let old = PKDrawing(strokes: [first, second])
      let records = try [
        InkDocument.Stroke(first, id: "first"), InkDocument.Stroke(second, id: "second"),
      ]
      var moved = first
      moved.transform = CGAffineTransform(translationX: 12, y: 23)
      let result = try InkDocument.Stroke.reconcile(
        PKDrawing(strokes: [moved, second]), previous: old, records: records)
      XCTAssertEqual(result.map(\.id), ["first", "second"])
      let split = try InkDocument.Stroke.reconcile(
        PKDrawing(strokes: [first, second]), previous: PKDrawing(strokes: [first]),
        records: [records[0]])
      XCTAssertEqual(split[0].id, "first")
      XCTAssertNotEqual(split[1].id, "first")
    }

    @MainActor func testResizePreservesZoomAndCenter() throws {
      let session = try editor(vault())
      let surface = InkCanvas.Surface(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
      let canvas = surface.canvas
      surface.update(
        InkCanvas(
          session: session, mode: .pen, color: .black, finger: false,
          revision: session.canvasRevision, tap: { _, _ in }, pin: { _, _ in }))
      surface.layoutIfNeeded()
      canvas.zoomScale = 2
      canvas.contentOffset = CGPoint(x: 300, y: 300)
      let x = canvas.contentOffset.x + canvas.bounds.width / 2
      let y = canvas.contentOffset.y + canvas.bounds.height / 2
      surface.frame.size = CGSize(width: 600, height: 420)
      surface.layoutIfNeeded()
      XCTAssertEqual(canvas.zoomScale, 2, accuracy: 0.01)
      XCTAssertEqual(canvas.contentOffset.x + canvas.bounds.width / 2, x, accuracy: 1)
      XCTAssertEqual(canvas.contentOffset.y + canvas.bounds.height / 2, y, accuracy: 1)
    }
  #else
    func testPointerHitWhileRefreshPending() throws {
      var page = InkDocument.Page.blank()
      let line = try InkDocument.Stroke.pointer(
        [.zero, CGPoint(x: 10, y: 42)], color: .black, marker: false)
      page.strokes = [line]
      XCTAssertEqual(page.hitStroke(CGPoint(x: 5, y: 21), cachedBounds: nil), 0)
      page.strokes[0].transform[4] = 100
      XCTAssertEqual(page.hitStroke(CGPoint(x: 105, y: 21), cachedBounds: nil), 0)
    }
  #endif

  #if os(macOS)
    @MainActor func testPointerSaveAndPatches() async throws {
      let session = try editor(vault())
      let pointer = InkPointer()
      session.prepareCanvas = { try pointer.requireFinished() }
      session.edit { $0.page.pins.append(.init(id: "a", x: 1, y: 2)) }
      pointer.append(CGPoint(x: 5, y: 5))
      pointer.append(CGPoint(x: 35, y: 35))
      do {
        _ = try await session.save()
        XCTFail("Saved during a drag")
      } catch { XCTAssertTrue(session.dirty) }
      let stroke = try InkDocument.Stroke.pointer(pointer.samples, color: .black, marker: false)
      session.edit { $0.page.strokes.append(stroke) }
      pointer.clear()
      let old = try stroke.pencilStroke().renderBounds
      var moved = session.current.page
      moved.strokes[0].transform[4] += 60
      let dirty = old.union(try moved.strokes[0].pencilStroke().renderBounds)
      let patch = try XCTUnwrap(InkPatch(page: moved, dirty: dirty, cached: [:]))
      XCTAssertTrue(patch.rect.contains(CGPoint(x: 70, y: 10)))
      moved.strokes = []
      let erased = try XCTUnwrap(InkPatch(page: moved, dirty: dirty, cached: [:]))
      XCTAssertEqual(erased.rect, patch.rect)
      XCTAssertNotEqual(
        erased.image.dataProvider?.data as Data?, patch.image.dataProvider?.data as Data?)
      _ = try await session.save()
      XCTAssertEqual(try editor(session.disk).current.page.strokes.count, 1)
    }
  #else
    @MainActor func testCanvasReloadPreservesHistoryAndPinGestures() throws {
      let session = try editor(vault())
      let surface = InkCanvas.Surface(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
      func reload(_ mode: InkMode) {
        surface.update(
          InkCanvas(
            session: session, mode: mode, color: .black, finger: false,
            revision: session.canvasRevision, tap: { _, _ in }, pin: { _, _ in }))
        surface.canvasViewDrawingDidChange(surface.canvas)
      }
      reload(.text)
      let hold = try XCTUnwrap(
        surface.gestureRecognizers?.compactMap { $0 as? UILongPressGestureRecognizer }.first)
      XCTAssertFalse(hold.isEnabled)
      reload(.pen)
      XCTAssertTrue(hold.isEnabled)
      XCTAssertFalse(session.dirty)
      let strokes = try InkExperiment.document(InkExperiment.drawing()).pages[0].strokes
      session.edit(resetCanvas: true) { $0.page.strokes = strokes }
      reload(.pin)
      XCTAssertFalse(hold.isEnabled)
      session.undo()
      reload(.select)
      XCTAssertTrue(session.canRedo)
      XCTAssertFalse(session.canUndo)
      session.redo()
      reload(.pen)
      XCTAssertEqual(session.current.page.strokes, strokes)
      try session.discard()
    }
  #endif
}
