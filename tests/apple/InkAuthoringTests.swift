import PDFKit
import PencilKit
import XCTest

@testable import Cairn

final class InkAuthoringTests: XCTestCase {
  private let path = "Field notes/Trail #1.cairnink"

  private func vault(infiniteCanvas: Bool = false) throws -> VaultDisk {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let disk = VaultDisk(root: root, recoveryRoot: root.appending(path: ".recovery"))
    try disk.createInk(path, infiniteCanvas: infiniteCanvas)
    return disk
  }

  @MainActor private func editor(_ disk: VaultDisk, draft: Draft? = nil) throws -> InkSession {
    let bytes = try draft.map { Data($0.body.utf8) } ?? disk.file(path).read()
    let session = InkSession(
      disk: disk, path: path, bytes: bytes, document: try InkDocument.read(bytes), index: 0,
      draft: draft)
    try session.adoptDraft()
    return session
  }

  func testNewHandwrittenNoteUsesSelectedPaperAndCanvas() throws {
    let disk = try vault()
    let path = try VaultDisk.inkPath("Field notes/Sketch")
    try disk.createInk(path, paper: .wideRuled, infiniteCanvas: true)
    let page = try XCTUnwrap(InkDocument.read(disk.file(path).read()).pages.first)
    XCTAssertEqual(page.paperTemplate, .wideRuled)
    XCTAssertTrue(page.isInfinite)
    XCTAssertEqual(page.bounds.size, InkDocument.Page.standard)
    XCTAssertThrowsError(try disk.createInk(path, paper: .graph))
    let markdown = try VaultDisk.notePath("Field notes/Sketch")
    try disk.createNote(markdown, template: "", stamp: NoteStamp())
    XCTAssertEqual(try disk.file(markdown).read(), Data())
    XCTAssertEqual(try InkDocument.read(disk.file(path).read()).pages.first, page)
  }

  @MainActor func testNewDrawingEditRequestExpiresOnNavigation() async throws {
    let disk = try vault()
    let library = Library()
    try disk.create("Other.md", data: Data())
    for preferred in ["missing.cairnink", path] {
      library.open(disk.root, select: preferred, editNewDrawing: true)
      for _ in 0..<100 where library.loading { try await Task.sleep(for: .milliseconds(25)) }
      XCTAssertFalse(library.loading)
      XCTAssertNil(library.error)
      XCTAssertEqual(library.newDrawing, preferred == path ? path : nil)
    }
    XCTAssertTrue(library.select("Other.md"))
    XCTAssertTrue(library.select(path))
    XCTAssertNil(library.newDrawing)
  }

  @MainActor func testPagesAreDefaultAndInheritPaper() async throws {
    let disk = try vault()
    let session = try editor(disk)
    XCTAssertFalse(session.current.page.isInfinite)
    XCTAssertNil(session.current.page.paperTemplate)
    XCTAssertEqual(session.current.page.editorSize, InkDocument.Page.standard)
    session.edit { $0.page.paperTemplate = .smallGraph }
    session.edit {
      let next = InkDocument.Page.blank(paper: $0.page.paperTemplate)
      $0.document.pages.append(next)
    }
    _ = try await session.save()
    let pages = try editor(disk).current.document.pages
    XCTAssertEqual(pages.count, 2)
    XCTAssertTrue(pages.allSatisfy { !$0.isInfinite && $0.paperTemplate == .smallGraph })
  }

  @MainActor func testPaperAndCanvasRoundTrip() async throws {
    let disk = try vault(infiniteCanvas: true)
    let session = try editor(disk)
    session.edit { $0.page.paperTemplate = .smallGraph }
    XCTAssertEqual(session.current.page.bounds.size, InkDocument.Page.standard)
    XCTAssertEqual(session.current.page.editorSize.width, 2 * InkDocument.Page.limit)
    session.edit {
      $0.page.pins.append(.init(id: "far", x: 1500, y: 2600))
      $0.page.boxes.append(
        .init(
          id: "label", text: "Far", x: 2100, y: 1800,
          width: 100, height: 60, fontSize: 20))
    }
    XCTAssertGreaterThanOrEqual(session.current.page.width, 2200)
    XCTAssertGreaterThanOrEqual(session.current.page.height, 2600)
    session.undo()
    XCTAssertEqual(session.current.page.bounds.size, InkDocument.Page.standard)
    session.redo()
    _ = try await session.save()
    let reopened = try editor(disk)
    XCTAssertEqual(reopened.current.page, session.current.page)
    reopened.edit {
      $0.page.pins = []
      $0.page.boxes = []
      $0.page.paperTemplate = .blank
    }
    _ = try await reopened.save()
    let reset = try editor(disk)
    XCTAssertTrue(reset.current.page.isInfinite)
    XCTAssertEqual(reset.current.page.paperTemplate, .blank)
    XCTAssertEqual(reset.current.page.editorSize, session.current.page.editorSize)
  }

  func testInspectorAcceptsEveryApplePaperTemplate() throws {
    var page = InkDocument.Page.blank()
    for template in InkDocument.Paper.allCases {
      page.paperTemplate = template
      let bytes = try InkDocument(pages: [page]).encoded()
      XCTAssertNoThrow(try inspectInk(data: bytes), template.rawValue)
    }
  }

  @MainActor func testCanvasExpandsForTransformedInk() throws {
    let session = try editor(vault(infiniteCanvas: true))
    var stroke = try InkExperiment.document(InkExperiment.drawing()).pages[0].strokes[0]
    stroke.transform[4] += 2000
    stroke.transform[5] += 3000
    session.edit { $0.page.strokes.append(stroke) }
    XCTAssertTrue(session.current.page.bounds.contains(try stroke.pencilStroke().renderBounds))
    session.undo()
    XCTAssertEqual(session.current.page.bounds.size, InkDocument.Page.standard)
  }

  @MainActor func testCanvasExpandsAroundFixedOrigin() async throws {
    let disk = try vault(infiniteCanvas: true)
    let session = try editor(disk)
    let id = session.current.page.id
    var stroke = try InkExperiment.document(InkExperiment.drawing()).pages[0].strokes[0]
    stroke.transform[4] -= 1200
    stroke.transform[5] -= 1400
    session.edit {
      $0.page.strokes.append(stroke)
      $0.page.pins.append(.init(id: "north", x: 120, y: -2400))
      $0.page.boxes.append(
        .init(id: "west", text: "West", x: -2600, y: 80, width: 150, height: 44, fontSize: 20))
    }
    let page = session.current.page
    XCTAssertEqual(page.bounds, CGRect(x: -2816, y: -2560, width: 3584, height: 3584))
    XCTAssertTrue(page.bounds.contains(try stroke.pencilStroke().renderBounds))
    XCTAssertTrue(page.recognitionTiles.contains { $0.core.contains(CGPoint(x: -1000, y: -1200)) })
    session.undo()
    XCTAssertEqual(session.current.page.bounds.origin, .zero)
    session.redo()
    _ = try await session.save()
    let reopened = try editor(disk)
    let doc = reopened.current.document
    XCTAssertEqual(reopened.current.page, page)
    let pdf = try await InkPDF(document: doc, index: VaultIndex(disk), path: path)
    let exported = try XCTUnwrap(PDFDocument(data: pdf.data))
    XCTAssertEqual(
      exported.page(at: 0)?.bounds(for: .mediaBox), CGRect(origin: .zero, size: page.bounds.size))
    XCTAssertTrue(exported.string?.contains("West") == true)
    XCTAssertEqual(doc.location("page=\(id)&x=50&y=60").point, CGPoint(x: 50, y: 60))
    XCTAssertEqual(doc.location("page=\(id)&x=120&y=-2400"), doc.location("^north"))
    XCTAssertTrue(doc.location("page=\(id)&x=-3000&y=0").missing)
    XCTAssertTrue(reopened.current.page.isInfinite)
  }

  func testGuideAlignmentInZoomedCrop() {
    let crop = CGRect(x: 13, y: 21, width: 80, height: 70)
    XCTAssertTrue(InkDocument.Paper.blank.guides(in: crop).isEmpty)
    let graph = InkDocument.Paper.graph.guides(in: crop, scale: 2)
    let ruled = InkDocument.Paper.narrowRuled.guides(in: crop, scale: 2)
    XCTAssertEqual(ruled.boundingBox, CGRect(x: 0, y: 19, width: 80, height: 40))
    XCTAssertEqual(graph.boundingBox, CGRect(origin: .zero, size: crop.size))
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
    session.close()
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

  private func keptPins(_ disk: VaultDisk) throws -> [[String]] {
    var warnings: [String] = []
    let kept = try disk.drafts(warnings: &warnings).map {
      try InkDocument.read(Data($0.body.utf8)).pages[0].pins.map(\.id)
    }
    XCTAssertEqual(warnings, [])
    return kept.sorted { $0.lexicographicallyPrecedes($1) }
  }

  @MainActor private func addPin(_ id: String, to session: InkSession) throws {
    XCTAssertTrue(session.edit { $0.page.pins.append(.init(id: id, x: 10, y: 20)) })
    try session.flush()
  }

  @MainActor func testSavingOrDiscardingKeepsAnotherWindowsDrawingDraft() async throws {
    let disk = try vault()
    let (saving, discarding, open) = (try editor(disk), try editor(disk), try editor(disk))
    try addPin("saving", to: saving)
    try addPin("discarding", to: discarding)
    try addPin("open", to: open)
    XCTAssertEqual(try keptPins(disk), [["discarding"], ["open"], ["saving"]])
    _ = try await saving.save()
    XCTAssertEqual(try keptPins(disk), [["discarding"], ["open"]])
    try discarding.discard()
    XCTAssertEqual(try keptPins(disk), [["open"]])
  }

  @MainActor func testTwoWindowsResumingOneDraftKeepSeparateEdits() throws {
    let disk = try vault()
    try addPin("start", to: editor(disk))
    let draft = try XCTUnwrap(VaultIndex(disk).drafts.first)
    let (first, second) = (try editor(disk, draft: draft), try editor(disk, draft: draft))
    try addPin("second", to: second)
    try first.discard()
    XCTAssertEqual(try keptPins(disk), [["start", "second"]])
    // Before either has edited, the draft they resumed is the only copy.
    second.close()
    let kept = try XCTUnwrap(VaultIndex(disk).drafts.first)
    let (third, fourth) = (try editor(disk, draft: kept), try editor(disk, draft: kept))
    try third.discard()
    XCTAssertEqual(try keptPins(disk), [["start", "second"]])
    try fourth.discard()
    XCTAssertEqual(try keptPins(disk), [])
  }

  @MainActor func testResumedDraftReplacesItsSource() throws {
    let disk = try vault()
    try addPin("start", to: editor(disk))
    let draft = try XCTUnwrap(VaultIndex(disk).drafts.first)
    let resumed = try editor(disk, draft: draft)
    try addPin("more", to: resumed)
    XCTAssertEqual(try keptPins(disk), [["start", "more"]])
    try resumed.discard()
    XCTAssertEqual(try keptPins(disk), [])
  }

  @MainActor func testDiscardingKeepsTheDraftOfAnotherOpenWindow() async throws {
    let disk = try vault()
    let open = try editor(disk)
    try addPin("open", to: open)
    let draft = try XCTUnwrap(VaultIndex(disk).drafts.first)
    try editor(disk, draft: draft).discard()
    XCTAssertEqual(try keptPins(disk), [["open"]])
    // A draft removed in any other way is written again.
    try disk.clear(path, session: draft.session)
    try open.flush()
    XCTAssertEqual(try keptPins(disk), [["open"]])
    // Leaving the app takes the asynchronous route.
    try disk.clear(path, session: draft.session)
    await open.flushOnInactive()
    XCTAssertEqual(try keptPins(disk), [["open"]])
    // A newer revision than the one resumed is never removed.
    let old = try XCTUnwrap(VaultIndex(disk).drafts.first)
    try addPin("later", to: open)
    open.close()
    try editor(disk, draft: old).discard()
    XCTAssertEqual(try keptPins(disk), [["open", "later"]])
  }

  @MainActor func testResumedDraftOutlivesTheWindowThatWroteIt() throws {
    let disk = try vault()
    let writer = try editor(disk)
    try addPin("open", to: writer)
    let resumed = try editor(disk, draft: XCTUnwrap(VaultIndex(disk).drafts.first))
    try writer.discard()
    XCTAssertEqual(try keptPins(disk), [["open"]])
    try resumed.discard()
    XCTAssertEqual(try keptPins(disk), [])
  }

  @MainActor func testIndexKeepsAnOpenWindowsDraftThatMatchesTheSavedDrawing() async throws {
    let disk = try vault()
    let open = try editor(disk)
    try addPin("open", to: open)
    let draft = try XCTUnwrap(VaultIndex(disk).drafts.first)
    _ = try await editor(disk, draft: draft).save()
    XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
    XCTAssertEqual(try keptPins(disk), [["open"]])
    open.close()
    _ = try VaultIndex(disk)
    XCTAssertEqual(try keptPins(disk), [])
  }

  @MainActor func testIndexOffersDrawingDraftsOneAtATime() throws {
    let disk = try vault()
    try addPin("one", to: editor(disk))
    try addPin("two", to: editor(disk))
    let index = try VaultIndex(disk)
    XCTAssertEqual(index.drafts.map(\.path), [path])
    XCTAssertEqual(try keptPins(disk), [["one"], ["two"]])
    try editor(disk, draft: index.drafts[0]).discard()
    let next = try XCTUnwrap(VaultIndex(disk).drafts.first)
    XCTAssertNotEqual(next.body, index.drafts[0].body)
    try editor(disk, draft: next).discard()
    XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
  }

  func testUnreadableSessionDrawingDraftsCanBeArchived() throws {
    let disk = try vault()
    let saved = try disk.file(path).read()
    try disk.checkpoint("incompatible", path: path, original: saved, session: UUID().uuidString)
    let digest = try XCTUnwrap(VaultIndex(disk).incompatibleDrawings[path])
    try disk.archiveDrawingDraft(path, expecting: digest)
    XCTAssertFalse(disk.hasDraft(path))
    // A draft that is not valid JSON at all.
    let key = VaultDisk.digest(Data(path.utf8))
    try Data("damaged".utf8).write(
      to: disk.recovery.appending(path: key + "." + UUID().uuidString + ".draft"))
    let damaged = try XCTUnwrap(VaultIndex(disk).incompatibleDrawings[path])
    try disk.archiveDrawingDraft(path, expecting: damaged)
    XCTAssertTrue(try VaultIndex(disk).incompatibleDrawings.isEmpty)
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
    let resumed = try editor(disk, draft: draft)
    XCTAssertTrue(resumed.recovered)
    XCTAssertEqual(resumed.current.document, prior)
    try resumed.discard()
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

    @MainActor func testAudioHitTargetUsesFullBoxHeight() throws {
      let disk = try vault()
      let session = try editor(disk)
      let target = "Field notes/Recording.m4a"
      try disk.create(target, data: Data([1]))
      let embed = "![[" + (target as NSString).lastPathComponent + "]]"
      XCTAssertTrue(session.edit {
        $0.page.boxes.append(.init(id: "audio", text: embed, markdown: true,
          x: 20, y: 30, width: 210, height: 44, fontSize: 18))
      })
      let surface = InkCanvas.Surface(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
      surface.update(InkCanvas(session: session, mode: .text, index: try VaultIndex(disk),
        color: .black, finger: false, revision: session.canvasRevision, tap: { _, _ in }, pin: { _, _ in }))
      surface.layoutIfNeeded()
      let label = try XCTUnwrap(surface.subviews.flatMap(\.subviews).first { $0.accessibilityIdentifier == "audio" })
      XCTAssertEqual(label.frame.height, 44 * surface.canvas.zoomScale, accuracy: 0.01)
    }

    @MainActor func testChangingThicknessReconfiguresCurrentPencilTool() throws {
      let session = try editor(vault())
      let surface = InkCanvas.Surface(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
      for (mode, width) in [(InkMode.pen, 3.0), (.pen, 5.0), (.marker, 18.0), (.marker, 24.0)] {
        surface.update(
          InkCanvas(
            session: session, mode: mode, thickness: width, color: .black, finger: false,
            revision: session.canvasRevision, tap: { _, _ in }, pin: { _, _ in }))
        let tool = try XCTUnwrap(surface.canvas.tool as? PKInkingTool)
        XCTAssertEqual(tool.width, width)
      }
      XCTAssertFalse(session.dirty)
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

    @MainActor func testInfiniteCanvasScrollAndMoveStrokeAcrossOrigin() throws {
      let session = try editor(vault(infiniteCanvas: true))
      let surface = InkCanvas.Surface(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
      surface.update(
        InkCanvas(
          session: session, mode: .pen, color: .black, finger: false,
          revision: session.canvasRevision, tap: { _, _ in }, pin: { _, _ in }))
      surface.layoutIfNeeded()
      let canvas = surface.canvas
      let workspace = session.current.page.editorBounds
      XCTAssertEqual(canvas.contentSize.width, workspace.width * canvas.zoomScale, accuracy: 1)
      XCTAssertEqual(canvas.contentSize.height, workspace.height * canvas.zoomScale, accuracy: 1)
      func visible() -> CGRect {
        let z = canvas.zoomScale
        return CGRect(
          x: canvas.contentOffset.x / z + workspace.minX,
          y: canvas.contentOffset.y / z + workspace.minY,
          width: canvas.bounds.width / z, height: canvas.bounds.height / z)
      }
      XCTAssertTrue(visible().contains(CGPoint(x: 100, y: 100)))
      canvas.zoomScale = 2
      canvas.contentOffset = .zero
      XCTAssertTrue(visible().contains(CGPoint(x: workspace.minX + 10, y: workspace.minY + 10)))
      canvas.contentOffset = CGPoint(
        x: canvas.contentSize.width - canvas.bounds.width,
        y: canvas.contentSize.height - canvas.bounds.height)
      XCTAssertTrue(visible().contains(CGPoint(x: workspace.maxX - 10, y: workspace.maxY - 10)))

      // Move the same PencilKit stroke from negative coordinates back onto the original sheet.
      var stroke = InkExperiment.drawing().strokes[0]
      for offset in [-500.0, 100.0] {
        stroke.transform = CGAffineTransform(
          translationX: offset - workspace.minX, y: offset - workspace.minY)
        canvas.drawing = PKDrawing(strokes: [stroke])
        surface.canvasViewDrawingDidChange(canvas)
        let recorded = try XCTUnwrap(session.current.page.strokes.first)
        XCTAssertEqual(recorded.transform[4], offset, accuracy: 0.01)
        XCTAssertEqual(recorded.transform[5], offset, accuracy: 0.01)
      }
      XCTAssertLessThan(session.current.page.bounds.minX, 0)
      XCTAssertTrue(session.current.page.isInfinite)
    }

    @MainActor func testPencilKitRoundTripAcrossOrigin() throws {
      let session = try editor(vault(infiniteCanvas: true))
      var stroke = InkExperiment.drawing().strokes[0]
      stroke.transform = CGAffineTransform(translationX: 15000, y: 14500)
      let drawing = PKDrawing(strokes: [stroke])
      let records = try InkDocument.Stroke.reconcile(
        drawing, previous: PKDrawing(), records: [],
        origin: session.current.page.editorBounds.origin)
      session.edit(resetCanvas: true) { $0.page.strokes = records }
      XCTAssertLessThan(session.current.page.bounds.minX, 0)
      XCTAssertLessThan(session.current.page.bounds.minY, 0)
      let surface = InkCanvas.Surface(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
      surface.update(
        InkCanvas(
          session: session, mode: .pen, color: .black, finger: false,
          revision: session.canvasRevision, tap: { _, _ in }, pin: { _, _ in }))
      surface.layoutIfNeeded()
      let restored = try XCTUnwrap(surface.canvas.drawing.strokes.first)
      XCTAssertEqual(restored.transform, stroke.transform)
      XCTAssertEqual(restored.renderBounds, stroke.renderBounds)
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
