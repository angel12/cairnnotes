import AVFoundation
import PDFKit
import XCTest

@testable import Cairn

final class InkVaultTests: XCTestCase {
  private let drawing = "Field/Creek.cairnink"
  private let summary = "Notes/Summary.md"

  private func vault() throws -> VaultDisk {
    let disk = try temporaryVault()
    try disk.create(drawing, data: exampleInk())
    let body =
      "🏔 [[Creek.cairnink#^diagram|slope]] [gap](../Field/Creek.cairnink#page=p1&x=145&y=100)\r\n[[/Field/Creek.cairnink#^diagram]] \u{60}[[Creek.cairnink]]\u{60}\r\n"
    try disk.create(summary, data: Data(body.utf8))
    return disk
  }

  private func makeClip(at url: URL) throws {
    let file = try AVAudioFile(
      forWriting: url,
      settings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000,
      ])
    let buffer = try XCTUnwrap(
      AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4410))
    buffer.frameLength = 4410
    let samples = try XCTUnwrap(buffer.floatChannelData)
    samples[0].initialize(repeating: 0, count: 4410)
    try file.write(from: buffer)
  }

  @MainActor func testRecordingRollbackKeepsPreviewAndPriorEdits() async throws {
    for dirty in [false, true] {
      let disk = try vault()
      let saved = InkDocument(pages: [.blank()])
      let bytes = try saved.encoded()
      let session = InkSession(disk: disk, path: drawing, bytes: bytes, document: saved, index: 0)
      let channel = try XCTUnwrap(session.startPreview(refreshEvery: 4))
      let stroke = try XCTUnwrap(
        InkExperiment.document(InkExperiment.drawing()).pages[0].strokes.first)
      if dirty { session.edit { $0.page.strokes.append(stroke) } }
      let before = session.current.document
      let url = try disk.recordingDraft(drawing, create: true)
      try makeClip(at: url)
      let clip = try NoteAttachment(draft: url)
      let conflict = "Field/" + clip.name
      XCTAssertThrowsError(
        try session.installMedia(clip) { embed in
          // Simulate an external file arriving after staging, so the final rename fails.
          try disk.create(conflict, data: Data([42]))
          return .init(
            id: "audio", text: embed, markdown: true, x: 0, y: 0,
            width: 210, height: 44, fontSize: 18)
        })
      XCTAssertEqual(try disk.file(conflict).read(), Data([42]))
      XCTAssertEqual(try Data(contentsOf: url), clip.data)
      XCTAssertEqual(session.current.document, before)
      XCTAssertEqual(session.dirty, dirty)
      XCTAssertEqual(session.edited, dirty)
      XCTAssertEqual(session.canUndo, dirty)
      XCTAssertFalse(session.canRedo)
      let drafts = try VaultIndex(disk).drafts
      if dirty {
        let draft = try XCTUnwrap(drafts.first)
        XCTAssertEqual(try InkDocument.read(Data(draft.body.utf8)), before)
      } else {
        XCTAssertTrue(drafts.isEmpty)
      }
      var next = stroke
      next.id = UUID().uuidString
      session.edit { $0.page.strokes.append(next) }
      session.stopPreview()
      var projection = try InkPreviewProjection(session: channel.id, bytes: bytes)
      var last: InkDocument?
      for await frame in channel.frames {
        try projection.receive(frame)
        if let document = projection.document { last = document }
      }
      XCTAssertEqual(last, session.current.document)
      try session.discard()
    }
  }

  @MainActor func testRecordingRetryAndMultipleDrafts() throws {
    let disk = try vault()
    let url = try disk.recordingDraft(drawing, create: true)
    try makeClip(at: url)
    let other = url.deletingLastPathComponent().appending(
      path:
        VaultDisk.digest(Data(drawing.utf8)) + "." + UUID().uuidString + ".m4a")
    try FileManager.default.copyItem(at: url, to: other)
    let first = try disk.recordingDraft(drawing)
    XCTAssertEqual(first.lastPathComponent, min(url.lastPathComponent, other.lastPathComponent))
    let a = NoteRecorder()
    let b = NoteRecorder()
    a.observe(disk, path: drawing)
    b.observe(disk, path: drawing)
    a.leave()
    XCTAssertTrue(b.canRetry)
    b.cancel()
    XCTAssertThrowsError(try disk.requireNoRecording(drawing))
    let clip = try NoteAttachment(draft: disk.recordingDraft(drawing))
    let bytes = try disk.file(drawing).read()
    let session = InkSession(
      disk: disk, path: drawing, bytes: bytes,
      document: try InkDocument.read(bytes), index: 0)
    let initial = session.current.document
    let asset = try session.installMedia(clip) { embed in
      .init(
        id: "audio", text: embed, markdown: true, x: 0, y: 0, width: 210, height: 44, fontSize: 18)
    }
    XCTAssertEqual(try disk.file(asset).read(), clip.data)
    XCTAssertEqual(try session.installMedia(clip) { _ in throw InkError.invalid }, asset)
    session.undo()
    XCTAssertEqual(session.current.document, initial)
    try session.discard()
  }

  @MainActor func testFailedRecordingRecoversAcrossWindowsAndRetriesWithoutDuplicates() throws {
    let disk = try vault()
    let url = try disk.recordingDraft(summary, create: true)
    try makeClip(at: url)
    let first = NoteRecorder()
    first.recover(disk, path: summary)
    XCTAssertTrue(first.canRetry)
    let second = NoteRecorder()
    second.recover(disk, path: summary)
    XCTAssertFalse(second.active)
    var attempted: String?
    first.finish { clip in
      _ = try clip.install(in: disk, beside: summary) { embed in
        attempted = embed
        throw VaultIssue("Note is busy")
      }
    }
    XCTAssertEqual(first.issue, "Note is busy")
    XCTAssertTrue(first.canRetry)
    XCTAssertTrue(try VaultIndex(disk).assets.filter(VaultIndex.isAudio).isEmpty)
    NoteRecorder.stopForTermination()
    XCTAssertFalse(first.active)
    XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    let move = try VaultIndex(disk).plan(from: summary, to: "Notes/Renamed.md")
    XCTAssertThrowsError(try disk.move(move))
    XCTAssertThrowsError(try disk.trash(summary))
    second.recover(disk, path: drawing)
    XCTAssertFalse(second.active)
    second.recover(disk, path: summary)
    XCTAssertTrue(second.active)
    second.finish { clip in
      let retried = try clip.install(in: disk, beside: summary) { embed in
        XCTAssertEqual(embed, attempted)
      }
      XCTAssertEqual(try disk.file(retried).read(), clip.data)
    }
    XCTAssertNil(second.issue)
    XCTAssertFalse(second.active)
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    XCTAssertNoThrow(try disk.move(move))
  }

  @MainActor func testRecordingHandoffAndCancellationAfterFailedInsert() throws {
    let disk = try vault()
    let url = try disk.recordingDraft(summary, create: true)
    try makeClip(at: url)
    #if os(iOS) && targetEnvironment(simulator)
      // Simulator files have no protection class to read back. Check the actual request.
      final class RecordingManager: FileManager, @unchecked Sendable {
        var requested: FileProtectionType?
        override func setAttributes(
          _ attributes: [FileAttributeKey: Any], ofItemAtPath path: String
        ) throws {
          requested = attributes[.protectionKey] as? FileProtectionType
          try super.setAttributes(attributes, ofItemAtPath: path)
        }
      }
      let manager = RecordingManager()
      try VaultDisk.protectRecording(url, using: manager)
      XCTAssertEqual(manager.requested, .completeUnlessOpen)
    #else
      try VaultDisk.protectRecording(url)
      #if os(iOS)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUnlessOpen)
      #endif
    #endif
    // Read fresh metadata. Some hosted Mac volumes accept the exclusion but
    // report false even for a file marked directly through Foundation.
    func excluded(_ file: URL) throws -> Bool {
      let fresh = URL(fileURLWithPath: file.path)
      return try XCTUnwrap(fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup)
    }
    var expected = true
    #if os(macOS)
      if Self.isVirtualMachine {
        var control = url.deletingLastPathComponent().appending(path: "control.m4a")
        defer { try? FileManager.default.removeItem(at: control) }
        try Data([1]).write(to: control)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try control.setResourceValues(values)
        expected = try excluded(control)
      }
    #endif
    XCTAssertEqual(try excluded(url), expected)
    let a = NoteRecorder()
    let b = NoteRecorder()
    a.observe(disk, path: summary)
    b.observe(disk, path: summary)
    XCTAssertTrue(a.active)
    XCTAssertFalse(b.active)
    a.close()
    XCTAssertTrue(b.canRetry)
    b.finish { clip in
      _ = try clip.install(in: disk, beside: summary) { _ in throw VaultIssue("No space") }
    }
    XCTAssertEqual(b.issue, "No space")
    b.cancel()
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    let names = try FileManager.default.contentsOfDirectory(
      atPath: disk.root.appending(path: "Notes").path)
    XCTAssertEqual(names, ["Summary.md"])
  }

  @MainActor func testIdenticalTakesRemainSeparateAndRetryPreservesExistingAsset() throws {
    let disk = try vault()
    let url = try disk.recordingDraft(drawing, create: true)
    try makeClip(at: url)
    let clip = try NoteAttachment(draft: url)
    let asset = try clip.install(in: disk, beside: drawing) { _ in }
    XCTAssertThrowsError(
      try clip.install(in: disk, beside: drawing) { _ in
        throw VaultIssue("Failed insertion")
      })
    let recorder = NoteRecorder()
    recorder.recover(disk, path: drawing)
    recorder.cancel()
    XCTAssertEqual(try disk.file(asset).read(), clip.data)
    let next = try disk.recordingDraft(drawing, create: true)
    try clip.data.write(to: next)
    let other = try NoteAttachment(draft: next)
    XCTAssertNotEqual(try other.install(in: disk, beside: drawing) { _ in }, asset)
    XCTAssertEqual(try VaultIndex(disk).assets.filter(VaultIndex.isAudio).count, 2)
  }

  @MainActor func testInvalidClipStaysRecoverableUntilExplicitCancel() throws {
    let disk = try vault()
    let url = try disk.recordingDraft(drawing, create: true)
    try Data([1, 2]).write(to: url)
    let recorder = NoteRecorder()
    recorder.recover(disk, path: drawing)
    recorder.finish { _ in XCTFail("Invalid audio should not be attached") }
    XCTAssertNotNil(recorder.issue)
    XCTAssertTrue(recorder.canRetry)
    recorder.cancel()
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    XCTAssertFalse(recorder.active)
  }

  func testAudioLinksFollowUnsavedText() {
    XCTAssertTrue(VaultIndex.audioLinks(in: "```\n![[First.m4a]]\n```").isEmpty)
    XCTAssertEqual(VaultIndex.audioLinks(in: "🎙 ![[First.m4a]]").first?.start, 3)
    XCTAssertEqual(VaultIndex.audioLinks(in: "![[First.m4a]]").map(\.target), ["First.m4a"])
    XCTAssertTrue(VaultIndex.audioLinks(in: "[[First.m4a]] ![[Image.jpg]]").isEmpty)
    XCTAssertEqual(
      VaultIndex.audioLinks(in: "typing ![[Second.M4A]]").map(\.target), ["Second.M4A"])
  }

  @MainActor func testPDFExportsWithMissingCorruptAndOversizedImages() async throws {
    let disk = try vault()
    try disk.create("Field/Bad.jpg", data: Data([1, 2]))
    try disk.create("Field/Large.jpg", data: Data(count: InkDocument.byteLimit + 1))
    let index = try VaultIndex(disk)
    let oversized = await NotePhoto.load(disk, path: "Field/Large.jpg")
    XCTAssertNil(oversized)
    var page = InkDocument.Page.blank()
    for (i, name) in ["Bad.jpg", "Large.jpg", "Missing.jpg"].enumerated() {
      page.boxes.append(
        .init(
          id: UUID().uuidString, text: "![[" + name + "]]", markdown: true,
          x: 10, y: Double(i * 100), width: 300, height: 80, fontSize: 18))
    }
    let pdf = try await InkPDF(
      document: InkDocument(pages: [page, .blank()]), index: index,
      path: drawing, disk: disk)
    XCTAssertEqual(pdf.skippedPhotos, ["Field/Bad.jpg", "Field/Large.jpg", "Missing.jpg"])
    XCTAssertEqual(PDFDocument(data: pdf.data)?.pageCount, 2)
  }

  @MainActor func testMediaEmbedsSurviveDrawingAndMarkdownReload() async throws {
    let disk = try vault()
    let audio = "Field/Recording.m4a"
    try disk.create(audio, data: Data([1, 2, 3]))
    let png = try XCTUnwrap(
      Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
      ))
    let (jpeg, size) = try NotePhoto.prepare(png)
    XCTAssertEqual(size, CGSize(width: 1, height: 1))
    let attachment = try NoteAttachment(photo: jpeg)
    let bytes = try disk.file(drawing).read()
    let session = InkSession(
      disk: disk, path: drawing, bytes: bytes, document: try InkDocument.read(bytes), index: 0)
    XCTAssertThrowsError(try session.installMedia(attachment) { embed in
      .init(id: "", text: embed, x: 0, y: 0, width: 1, height: 1, fontSize: 18)
    })
    XCTAssertFalse(try VaultIndex(disk).assets.contains("Field/" + attachment.name))
    let photo = try session.installMedia(attachment) { embed in
      .init(id: "photo", text: embed, markdown: true, x: 0, y: 0, width: 1, height: 1, fontSize: 18)
    }
    var page = InkDocument.Page.blank()
    for asset in [audio, photo] {
      XCTAssertTrue(asset.hasPrefix("Field/"))
      page.boxes.append(
        .init(
          id: UUID().uuidString,
          text: "![[" + (asset as NSString).lastPathComponent + "]]", markdown: true,
          x: 20, y: asset == photo ? 100 : 20, width: 320, height: asset == photo ? 320 : 44,
          fontSize: 18))
    }
    let source = "Field/Media.cairnink"
    try disk.create(source, data: InkDocument(pages: [page]).encoded())
    try disk.create("Field/Media.md", data: Data(page.boxes[0].text.utf8))
    let index = try VaultIndex(disk)
    let link = try XCTUnwrap(index.links["Field/Media.md"]?.first)
    XCTAssertEqual(index.target(link, from: "Field/Media.md"), audio)
    let doc = try InkDocument.read(disk.file(source).read())
    XCTAssertEqual(
      doc.pages[0].boxes.compactMap { $0.media(in: index, from: source) }, [audio, photo])
    var mixed = page.boxes[0]
    mixed.text += " text " + page.boxes[1].text
    XCTAssertNil(mixed.media(in: index, from: source))
    let pdf = try await InkPDF(document: doc, index: index, path: source, disk: disk)
    XCTAssertEqual(PDFDocument(data: pdf.data)?.pageCount, 1)
    XCTAssertTrue(pdf.skippedPhotos.isEmpty)
    XCTAssertThrowsError(try NoteAttachment(photo: Data()))
  }

  @MainActor func testDrawingDraftAdoptedAndDiscardedInAnotherWindow() async throws {
    let disk = try vault()
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(disk)
    let original = try disk.file(drawing).read()
    var doc = try InkDocument.read(original)
    doc.pages.append(.blank())
    var draft = Draft(
      path: drawing, base: "next", body: String(decoding: try doc.encoded(), as: UTF8.self),
      priorInkBase: VaultDisk.digest(original))
    try disk.checkpoint(draft)
    XCTAssertFalse(library.canSync(disk.root))
    try await library.refreshExternalChanges(disk)
    XCTAssertEqual(library.index.drafts.first?.base, VaultDisk.digest(original))
    draft.session = UUID().uuidString
    try disk.checkpoint(draft)
    try disk.clear(drawing)
    try await library.refreshExternalChanges(disk)
    XCTAssertEqual(library.index.drafts.first?.session, draft.session)
    XCTAssertFalse(library.canSync(disk.root))
    try disk.clear(drawing, session: draft.session)
    try await library.refreshExternalChanges(disk)
    XCTAssertTrue(library.index.drafts.isEmpty)
    XCTAssertTrue(library.canSync(disk.root))
  }

  func testInterruptedDrawingInstallRecognizesOnlyTheTwoExpectedBases() throws {
    let disk = try vault()
    let file = try disk.file(drawing)
    let original = try file.read()
    var document = try InkDocument.read(original)
    document.pages.append(.blank())
    let next = try document.encoded()
    document.pages.append(.blank())
    let pending = try document.encoded()
    try disk.checkpoint(
      Draft(
        path: drawing, base: VaultDisk.digest(next), body: String(decoding: pending, as: UTF8.self),
        priorInkBase: VaultDisk.digest(original)))
    let before = try XCTUnwrap(VaultIndex(disk).drafts.first)
    XCTAssertEqual(before.base, VaultDisk.digest(original))
    let checkpoint = try disk.draftDigest(drawing)
    let rebuilt = try XCTUnwrap(VaultIndex(disk, recoverDrafts: false).drafts.first)
    XCTAssertEqual(rebuilt.base, before.base)
    XCTAssertEqual(try disk.draftDigest(drawing), checkpoint)
    try file.replace(next, expecting: original)
    let after = try XCTUnwrap(VaultIndex(disk).drafts.first)
    XCTAssertEqual(after.base, VaultDisk.digest(next))
    XCTAssertEqual(try VaultIndex(disk, recoverDrafts: false).drafts.first?.base, after.base)
    XCTAssertEqual(Data(after.body.utf8), pending)
    document.pages.append(.blank())
    let external = try document.encoded()
    try file.replace(external, expecting: next)
    let conflict = try XCTUnwrap(VaultIndex(disk).drafts.first)
    XCTAssertNotEqual(try disk.saveInk(path: drawing, base: conflict.base, bytes: pending), drawing)
    XCTAssertEqual(try file.read(), external)
  }

  func testMoveDrawingThenSource() throws {
    let disk = try vault()
    let original = try disk.file(drawing).read()
    let destination = "Projects/Day #1/Grade 5%.cairnink"
    let index = try VaultIndex(disk)
    let plan = try index.plan(from: drawing, to: destination)
    XCTAssertEqual(plan.changes.map(\.path), [summary])
    XCTAssertEqual(plan.changes.first?.linkPreview.count, 3)
    XCTAssertEqual(try disk.file(summary).read(), plan.changes.first?.before)
    try disk.move(plan)
    let moved = try VaultIndex(disk)
    XCTAssertEqual(
      moved.text[summary],
      "🏔 [[Grade 5%25.cairnink#^diagram|slope]] [gap](../Projects/Day%20%231/Grade%205%25.cairnink#page=p1&x=145&y=100)\r\n[[/Projects/Day%20%231/Grade%205%25.cairnink#^diagram]] \u{60}[[Creek.cairnink]]\u{60}\r\n"
    )
    XCTAssertEqual(moved.backlinks(destination), [summary])
    XCTAssertEqual(moved.search("content:Δy"), [destination])
    let relocated = "Notes/Archive/Summary.md"
    try disk.move(moved.plan(from: summary, to: relocated))
    let final = try VaultIndex(disk)
    XCTAssertEqual(final.backlinks(destination), [relocated])
    XCTAssertEqual(
      final.links[relocated]?[1].target,
      "../../Projects/Day%20%231/Grade%205%25.cairnink#page=p1&x=145&y=100")
    let doc = try InkDocument.read(disk.file(destination).read())
    for link in try XCTUnwrap(final.links[relocated]) {
      XCTAssertEqual(final.target(link, from: relocated), destination)
      XCTAssertFalse(doc.location(link.fragment).missing)
    }
    XCTAssertEqual(try disk.file(destination).read(), original)
  }

  func testShadowingAndDuplicateNames() throws {
    let disk = try vault()
    try disk.createInk("Other/Lake.cairnink")
    try disk.create(
      "Notes/Existing.md", data: Data("[[Lake.cairnink|prior]] [prior](Lake.cairnink)".utf8))
    let target = "Notes/Lake.cairnink"
    let index = try VaultIndex(disk)
    XCTAssertThrowsError(try index.plan(from: drawing, to: "OTHER/lake.cairnink"))
    XCTAssertThrowsError(try index.plan(from: drawing, to: "Notes/Converted.md"))
    try disk.move(index.plan(from: drawing, to: target))
    let after = try VaultIndex(disk)
    XCTAssertEqual(after.backlinks(target), [summary])
    XCTAssertEqual(after.backlinks("Other/Lake.cairnink"), ["Notes/Existing.md"])
    for link in try XCTUnwrap(after.links["Notes/Existing.md"]) {
      XCTAssertEqual(after.target(link, from: "Notes/Existing.md"), "Other/Lake.cairnink")
    }
  }

  func testTrashRestoreAndCollision() throws {
    let disk = try vault()
    let original = try disk.file(drawing).read()
    let prose = try disk.file(summary).read()
    try disk.trash(drawing, expecting: original)
    let removed = try VaultIndex(disk)
    XCTAssertTrue(removed.drawings.isEmpty)
    XCTAssertTrue(removed.backlinks(drawing).isEmpty)
    XCTAssertEqual(removed.trash.map(\.path), [drawing])
    let entry = try XCTUnwrap(removed.trash.first)
    try disk.createInk(drawing)
    XCTAssertThrowsError(try disk.restore(entry))
    XCTAssertNotEqual(try disk.file(drawing).read(), original)
    try disk.trash(drawing)
    try disk.restore(entry)
    let restored = try VaultIndex(disk)
    XCTAssertEqual(restored.backlinks(drawing), [summary])
    XCTAssertEqual(restored.search("content:Δy"), [drawing])
    XCTAssertEqual(try disk.file(drawing).read(), original)
    XCTAssertEqual(try disk.file(summary).read(), prose)
    XCTAssertEqual(try scan(root: disk.root.path), [summary])
  }

  func testReviewRejectsCompetingEditsAndDrafts() throws {
    let disk = try vault()
    let plan = try VaultIndex(disk).plan(from: drawing, to: "New.cairnink")
    let original = try disk.file(drawing).read()
    try disk.checkpoint("Unsaved", path: summary, original: disk.file(summary).read())
    XCTAssertThrowsError(try disk.move(plan))
    try disk.clear(summary)
    let edited = try InkDocument(pages: [.blank()]).encoded()
    try disk.checkpoint(String(decoding: edited, as: UTF8.self), path: drawing, original: original)
    XCTAssertThrowsError(try disk.trash(drawing))
    XCTAssertThrowsError(try VaultIndex(disk).plan(from: drawing, to: plan.to))
    try disk.clear(drawing)
    try disk.file(drawing).replace(edited, expecting: original)
    XCTAssertThrowsError(try disk.move(plan))
    XCTAssertThrowsError(try disk.trash(drawing, expecting: original))
    XCTAssertEqual(try disk.file(summary).read(), plan.changes.first?.before)
    XCTAssertEqual(try disk.file(drawing).read(), edited)
  }

  func testInterruptedMoveReplay() throws {
    let disk = try vault()
    let plan = try VaultIndex(disk).plan(from: drawing, to: "Relocated.cairnink")
    let fm = FileManager.default
    try fm.createDirectory(at: disk.recovery, withIntermediateDirectories: true)
    let journal = disk.recovery.appending(path: "move.json")
    try JSONEncoder().encode(plan).write(to: journal)
    try fm.moveItem(at: disk.file(plan.from).url, to: disk.file(plan.to).url)
    let after = try VaultIndex(disk)
    XCTAssertEqual(after.backlinks(plan.to), [summary])
    XCTAssertFalse(fm.fileExists(atPath: journal.path))
  }

  func testInterruptedMoveWithReplacedDestination() throws {
    let disk = try vault()
    let plan = try VaultIndex(disk).plan(from: drawing, to: "Relocated.cairnink")
    let fm = FileManager.default
    try fm.createDirectory(at: disk.recovery, withIntermediateDirectories: true)
    let journal = disk.recovery.appending(path: "move.json")
    try JSONEncoder().encode(plan).write(to: journal)
    try fm.moveItem(at: disk.file(plan.from).url, to: disk.file(plan.to).url)
    let replacement = try InkDocument(pages: [.blank()]).encoded()
    try disk.file(plan.to).replace(replacement, expecting: disk.file(plan.to).read())
    let after = try VaultIndex(disk)
    XCTAssertTrue(after.warnings.contains { $0.contains("Drawing changed") })
    XCTAssertEqual(try disk.file(summary).read(), plan.changes.first?.before)
    XCTAssertEqual(try disk.file(plan.to).read(), replacement)
    XCTAssertFalse(fm.fileExists(atPath: journal.path))
  }

  func testPendingRecordingBlocksSyncBeforeAnyWrites() throws {
    let disk = try vault()
    let folder = try SyncFolder(root: disk.root, folder: "")
    let current = try folder.scan()
    let original = current.map { SyncRevision(fileID: UUID(), path: $0.key, bytes: $0.value) }
    let plan = try SyncPlan.make(
      base: original, remote: [], local: current, parent: UUID(), deleteMissing: false)
    let draft = try folder.vault.recordingDraft(summary, create: true)
    defer { try? FileManager.default.removeItem(at: draft) }
    try Data([1]).write(to: draft)
    XCTAssertThrowsError(try folder.install(plan, openPath: drawing) { XCTFail("Started writing") })
    XCTAssertEqual(try folder.scan(), current)
  }

  func testInterruptedSyncKeepsLateDrawing() throws {
    let disk = try vault()
    let folder = try SyncFolder(root: disk.root, folder: "")
    let current = try folder.scan()
    let newer = try InkDocument(pages: [.blank()]).encoded()
    let original = current.map { SyncRevision(fileID: UUID(), path: $0.key, bytes: $0.value) }
    let remote = original.map { item in
      item.path == drawing ? SyncRevision(fileID: item.fileID, path: drawing, bytes: newer) : item
    }
    let plan = try SyncPlan.make(
      base: original, remote: remote, local: current, parent: UUID(), deleteMissing: false)
    let late = try InkDocument(pages: [.blank(), .blank()]).encoded()
    try disk.file(drawing).replace(late, expecting: current[drawing]!)
    XCTAssertThrowsError(try folder.install(plan))
    let replay = plan.recovery(try folder.scan())
    try folder.install(replay)
    XCTAssertEqual(try disk.file(drawing).read(), newer)
    XCTAssertEqual(try disk.file("Field/Creek recovered 1.cairnink").read(), late)
    XCTAssertEqual(try VaultIndex(disk).drawings.count, 2)
  }

  func testMarkdownBoxesAndGraph() throws {
    let disk = try vault()
    let original = try disk.file(drawing).read()
    var doc = try InkDocument.read(original)
    doc.pages[0].boxes[0].markdown = true
    doc.pages[0].boxes[0].text = "**See** [notes](../Notes/Summary.md#Intro) #field"
    var plain = doc.pages[0].boxes[0]
    plain.id = "literal"
    plain.markdown = nil
    doc.pages[0].boxes.append(plain)
    let bytes = try writeInk(original: original, edited: doc.encoded())
    try disk.file(drawing).replace(bytes, expecting: original)
    let index = try VaultIndex(disk)
    XCTAssertEqual(index.backlinks(summary), [drawing])
    XCTAssertEqual(index.links[drawing]?.count, 1)
    XCTAssertEqual(index.search("tag:field"), [drawing])
    let graph = index.map(query: "", focus: drawing, depth: 1, isolates: false)
    XCTAssertEqual(graph.total, 2)
    XCTAssertFalse(graph.edges.isEmpty)
    let renamed = "Notes/Trip log.md"
    let plan = try index.plan(from: summary, to: renamed)
    XCTAssertEqual(plan.changes.first { $0.path == drawing }?.linkPreview.count, 1)
    try disk.move(plan)
    let moved = "Notes/Maps/Route.cairnink"
    let next = try VaultIndex(disk)
    XCTAssertEqual(next.backlinks(renamed), [drawing])
    try disk.move(next.plan(from: drawing, to: moved))
    let final = try VaultIndex(disk)
    XCTAssertEqual(final.backlinks(renamed), [moved])
    XCTAssertEqual(final.backlinks(moved), [renamed])
    let boxes = try InkDocument.read(disk.file(moved).read()).pages[0].boxes
    XCTAssertEqual(boxes[0].text, "**See** [notes](../Trip%20log.md#Intro) #field")
    XCTAssertEqual(boxes[1], plain)
    let line = ReadingLine(boxes[0].text, index: final, path: moved, includeNotes: true)
    XCTAssertEqual(line.drawings.values.first?.path, renamed)
    XCTAssertEqual(line.drawings.values.first?.fragment, "Intro")
  }

  func testRecognitionIsLocalAndVersioned() throws {
    let disk = try vault()
    let bytes = try disk.file(drawing).read()
    try disk.storeRecognition("Limestone", for: bytes)
    XCTAssertEqual(try VaultIndex(disk).search("content:Limestone"), [drawing])
    XCTAssertEqual(try disk.file(drawing).read(), bytes)
    try disk.storeRecognition("", for: bytes)
    XCTAssertTrue(try VaultIndex(disk).search("content:Limestone").isEmpty)
    try disk.storeRecognition("Limestone", for: bytes)
    try disk.file(drawing).replace(InkDocument(pages: [.blank()]).encoded(), expecting: bytes)
    XCTAssertTrue(try VaultIndex(disk).search("content:Limestone").isEmpty)
    XCTAssertTrue(try VaultIndex(disk).outdatedRecognition.contains(drawing))
    XCTAssertEqual(try InkDocument.Page.blank().recognizeInk(), "")
  }

  func testIndependentEditsAndConflicts() throws {
    let disk = try vault()
    let base = try disk.file(drawing).read()
    func edit(_ change: (inout InkDocument.Page) -> Void) throws -> Data {
      var doc = try InkDocument.read(base)
      change(&doc.pages[0])
      return try writeInk(original: base, edited: doc.encoded())
    }
    let erased = try edit { $0.strokes.removeFirst() }
    let moved = try edit { $0.strokes[0].transform[4] += 10 }
    let otherMove = try edit { $0.strokes[0].transform[5] += 10 }
    let label = try edit { $0.boxes[0].text = "Hill" }
    let renamed = try edit { $0.boxes[0].text = "Cliff" }
    for (a, b) in [(erased, moved), (moved, otherMove), (label, renamed)] {
      XCTAssertNil(mergeInk(base: base, local: a, remote: b))
      XCTAssertNil(mergeInk(base: base, local: b, remote: a))
    }
    let combined = try XCTUnwrap(mergeInk(base: base, local: moved, remote: label))
    XCTAssertEqual(mergeInk(base: base, local: label, remote: moved), combined)
    let page = try InkDocument.read(combined).pages[0]
    XCTAssertEqual(page.boxes[0].text, "Hill")
    XCTAssertEqual(page.strokes, try InkDocument.read(moved).pages[0].strokes)
    let addA = try edit { $0.pins.append(.init(id: "left", x: 1, y: 1)) }
    let addB = try edit { $0.pins.append(.init(id: "right", x: 2, y: 2)) }
    let added = try XCTUnwrap(mergeInk(base: base, local: addA, remote: addB))
    XCTAssertEqual(try InkDocument.read(added).pages[0].pins.count, 3)
    XCTAssertEqual(mergeInk(base: base, local: addB, remote: addA), added)
    let id = UUID()
    let plan = try SyncPlan.make(
      base: [.init(fileID: id, path: drawing, bytes: base)],
      remote: [.init(fileID: id, path: drawing, bytes: moved)], local: [drawing: label],
      parent: UUID(), deleteMissing: false)
    XCTAssertEqual(plan.output, [drawing: combined])
  }

  @MainActor func testExtendAndReorder() throws {
    let disk = try vault()
    let bytes = try disk.file(drawing).read()
    let session = InkSession(
      disk: disk, path: drawing, bytes: bytes, document: try InkDocument.read(bytes), index: 0)
    session.edit {
      $0.page.height += 1024
      $0.document.pages.append(.blank())
    }
    session.movePage(1)
    XCTAssertEqual(session.current.document.location("^diagram").page, 1)
    session.undo()
    XCTAssertEqual(session.current.document.location("^diagram").page, 0)
    session.redo()
    try session.flush()
    try session.discard()
    #if os(macOS)
      let stroke = try InkDocument.Stroke.pointer(
        [.zero, CGPoint(x: 10, y: 42)], color: .black, marker: false)
      XCTAssertEqual(try stroke.pencilStroke().path.count, 2)
      XCTAssertEqual(stroke.tool, .pen)
      let thick = try InkDocument.Stroke.pointer(
        [.zero, CGPoint(x: 5, y: 10)], color: .blue, marker: true, thickness: 24)
      XCTAssertEqual(thick.points.map(\.width), [24, 24])
      XCTAssertTrue(stroke.hit(CGPoint(x: 5, y: 21)))
      XCTAssertFalse(stroke.hit(CGPoint(x: 0, y: 42)))
    #endif
  }

  @MainActor func testExportAndRecognition() async throws {
    let disk = try vault()
    var doc = try InkDocument.read(disk.file(drawing).read())
    doc.pages.append(.blank())
    let export = try await InkPDF(document: doc, index: VaultIndex(disk), path: drawing)
    let pdf = try XCTUnwrap(PDFDocument(data: export.data))
    XCTAssertEqual(pdf.pageCount, 2)
    XCTAssertEqual(pdf.page(at: 0)?.bounds(for: .mediaBox), doc.pages[0].bounds)
    XCTAssertEqual(pdf.page(at: 1)?.bounds(for: .mediaBox), doc.pages[1].bounds)
    XCTAssertTrue(pdf.string?.contains("Slope") == true)
    #if os(macOS)
      // Vision's text model needs the Neural Engine, which macOS virtual machines such as
      // GitHub-hosted runners do not expose; the export checks above still run there.
      if Self.isVirtualMachine {
        throw XCTSkip("Vision text recognition needs a physical Mac")
      }
      // Exercise the actual Vision request without assuming a transcription of a diagram.
      _ = try doc.pages[0].recognizeInk()
    #endif
  }

  func testUnreadableDraftArchiveAndCoordinates() throws {
    let disk = try vault()
    let saved = try disk.file(drawing).read()
    let point = InkDocument.Pin(id: "point", x: 40, y: 100)
    let fixed = try disk.fixedLink(path: drawing, pageID: "p1", pin: point)
    XCTAssertEqual(noteLinks(source: fixed).first?.fragment, "page=p1&x=40.0&y=100.0")
    XCTAssertThrowsError(try disk.fixedLink(path: drawing, pageID: "unsaved", pin: point))
    XCTAssertThrowsError(
      try disk.fixedLink(path: drawing, pageID: "p1", pin: .init(id: "new", x: 40, y: 1100)))
    try disk.checkpoint("incompatible", path: drawing, original: saved)
    let index = try VaultIndex(disk)
    let digest = try XCTUnwrap(index.incompatibleDrawings[drawing])
    XCTAssertEqual(try VaultIndex.readDrawing(disk.file(drawing)).data, saved)
    try disk.checkpoint("later", path: drawing, original: saved)
    XCTAssertThrowsError(try disk.archiveDrawingDraft(drawing, expecting: digest))
    let archived = try disk.archiveDrawingDraft(drawing, expecting: disk.draftDigest(drawing))
    XCTAssertEqual(
      try JSONDecoder().decode(Draft.self, from: Data(contentsOf: archived)).body, "later")
    XCTAssertTrue(try VaultIndex(disk).incompatibleDrawings.isEmpty)
    XCTAssertEqual(try disk.file(drawing).read(), saved)
  }

  @MainActor func testSavedDrawingExportWithPendingDraft() async throws {
    let disk = try vault()
    let saved = try disk.file(drawing).read()
    var draft = try InkDocument.read(saved)
    draft.pages.append(.blank())
    try disk.checkpoint(
      String(decoding: draft.encoded(), as: UTF8.self), path: drawing, original: saved)
    let index = try VaultIndex(disk)
    let original = try InkDocument.read(VaultIndex.readDrawing(disk.file(drawing)).data)
    let pdf = try await InkPDF(document: original, index: index, path: drawing)
    XCTAssertEqual(PDFDocument(data: pdf.data)?.pageCount, 1)
    let recovered = try XCTUnwrap(VaultIndex(disk).drafts.first)
    XCTAssertEqual(try InkDocument.read(Data(recovered.body.utf8)).pages.count, 2)
    XCTAssertThrowsError(try index.plan(from: drawing, to: "Moved.cairnink"))
  }

  @MainActor func testLinkedDrawingPreviewAndCheckpointCost() async throws {
    let disk = try vault()
    var doc = try InkDocument.read(disk.file(drawing).read())
    let sample = doc.pages[0].strokes[0]
    doc.pages[0].boxes[0].markdown = true
    doc.pages[0].boxes[0].text = "[notes](../Notes/Summary.md#Intro)"
    let count = 1_048_576 / (try JSONEncoder().encode(sample).count)
    doc.pages[0].strokes = (0..<count).map { n in
      var item = sample
      item.id = "s-\(n)"
      return item
    }
    let data = try doc.encoded()
    for i in 0..<8 { try disk.create("Maps/Sheet-\(i).cairnink", data: data) }
    let index = try VaultIndex(disk)
    let start = Date()
    let plan = try await Task.detached { [summary] in
      try index.plan(from: summary, to: "Notes/New.md")
    }.value
    XCTAssertEqual(plan.changes.filter { VaultIndex.isInk($0.path) }.count, 8)
    print("Ink timing · preview · 8 × \(data.count) bytes · \(Date().timeIntervalSince(start)) s")
    let session = InkSession(
      disk: disk, path: "Maps/Sheet-0.cairnink", bytes: data, document: doc, index: 0)
    session.edit { state in
      for i in 1...3 {
        var p = doc.pages[0]
        p.id = "page-\(i)"
        p.boxes = []
        p.pins = []
        for j in p.strokes.indices { p.strokes[j].id = "copy-\(i)-\(j)" }
        state.document.pages.append(p)
      }
    }
    let checkpointStart = Date()
    await session.flushOnInactive()
    XCTAssertEqual(session.status, "Draft protected")
    print("Ink timing · dense checkpoint · \(Date().timeIntervalSince(checkpointStart)) s")
    XCTAssertEqual(try VaultIndex(disk).drafts.count, 1)
    try session.discard()
  }
}
