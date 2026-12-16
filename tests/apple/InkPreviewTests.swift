import CryptoKit
import XCTest

@testable import Cairn

final class InkPreviewTests: XCTestCase {
  private func fixture() throws -> InkDocument {
    try InkExperiment.document(InkExperiment.drawing())
  }

  @MainActor private func editor(_ document: InkDocument, recovered: Bool = false) throws
    -> InkSession
  {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let disk = VaultDisk(root: root, recoveryRoot: root.appending(path: ".recovery"))
    let bytes = try document.encoded()
    let path = "Replay.cairnink"
    let draft = Draft(
      path: path, base: VaultDisk.digest(bytes), body: String(decoding: bytes, as: UTF8.self))
    return InkSession(
      disk: disk, path: path, bytes: bytes, document: document, index: 0,
      draft: recovered ? draft : nil)
  }

  @MainActor func testReplayAcceptedGesturesAndHistory() async throws {
    let strokes = try fixture().pages[0].strokes
    let saved = InkDocument(pages: [.blank(), .blank()])
    let session = try editor(saved)
    let channel = try XCTUnwrap(session.startPreview(refreshEvery: 4))
    var expected = [saved]
    func record() { expected.append(session.current.document) }
    session.edit { $0.page.strokes.append(strokes[0]) }
    record()
    session.edit { $0.page.strokes.append(strokes[1]) }
    record()
    session.beginPreviewGesture()
    session.edit { $0.page.strokes[0].transform[4] = 10 }
    session.settlePreviewGesture()
    // The final callback arrives just after pen lift, before the next gesture.
    session.edit(coalesce: true) { $0.page.strokes[0].transform[4] = 17 }
    session.beginPreviewGesture()
    session.finishPreviewGesture(cancelled: false)
    record()
    var left = strokes[0]
    var right = strokes[0]
    left.id = "left"
    right.id = "right"
    left.points = Array(left.points.prefix(4))
    right.points = Array(right.points.suffix(5))
    session.edit { $0.page.strokes.replaceSubrange(0...0, with: [left, right]) }
    record()
    session.undo()
    record()
    session.redo()
    record()
    session.select(1)
    session.edit { $0.page.strokes.append(strokes[2]) }
    record()
    session.edit { $0.page.strokes[0].transform[4] += 1 }
    record()
    XCTAssertFalse(session.edit { $0.page.strokes.append(strokes[2]) })
    session.edit { $0.page.pins.append(.init(id: "pin", x: 1, y: 1)) }
    try session.discard()

    let bytes = try saved.encoded()
    var projection = try InkPreviewProjection(session: channel.id, bytes: bytes)
    var late = projection
    var actual = [InkDocument]()
    for await frame in channel.frames {
      let decoded = try JSONDecoder().decode(
        InkPreviewFrame.self, from: JSONEncoder().encode(frame))
      try projection.receive(decoded)
      if let document = projection.document { actual.append(document) }
      if frame.sequence >= 9 { try late.receive(decoded) }
      if frame.sequence == 9 { XCTAssertEqual(late.document, expected.last) }
    }
    XCTAssertEqual(actual, expected)
    XCTAssertNil(projection.document)
    XCTAssertNil(late.document)
  }

  @MainActor func testRecoveredAndCancelledGestures() async throws {
    let saved = try fixture()
    let recovered = try editor(saved, recovered: true)
    XCTAssertNil(recovered.startPreview(refreshEvery: 2))
    let session = try editor(saved)
    let channel = try XCTUnwrap(session.startPreview(refreshEvery: 2))
    session.beginPreviewGesture()
    session.edit { $0.page.strokes.removeAll() }
    session.finishPreviewGesture(cancelled: true)
    try session.discard()
    var sequences = [Int]()
    for await frame in channel.frames { sequences.append(frame.sequence) }
    XCTAssertEqual(sequences, [1, 2])
  }

  @MainActor func testSplitEraseIsAtomicAndDiscardEndsPreview() async throws {
    let saved = try fixture()
    let session = try editor(saved)
    let channel = try XCTUnwrap(session.startPreview(refreshEvery: 10))
    var a = saved.pages[0].strokes[0]
    var b = a
    a.id = "a"
    b.id = "b"
    a.points.removeLast(7)
    b.points.removeFirst(7)
    session.edit { $0.page.strokes.replaceSubrange(0...0, with: [a, b]) }
    let edited = session.current.document
    try session.discard()
    var frames = [InkPreviewFrame]()
    for await frame in channel.frames { frames.append(frame) }
    XCTAssertEqual(frames.count, 3)
    guard frames.count == 3, case .delta(let change) = frames[1].payload,
      case .end = frames[2].payload
    else { return XCTFail("Expected one change before Discard") }
    XCTAssertEqual(change.pages.count, 1)
    XCTAssertEqual(change.pages.first?.removed, ["s0"])
    XCTAssertEqual(change.pages.first?.inserted, [a, b])
    XCTAssertEqual(try change.applying(to: saved), edited)
  }

  func testGapDuplicatesInvalidAndStaleFrames() throws {
    let saved = try fixture()
    let bytes = try saved.encoded()
    let base = VaultDisk.digest(bytes)
    let id = UUID()
    var receiver = try InkPreviewProjection(session: id, bytes: bytes)
    var edited = saved
    edited.pages[0].strokes.swapAt(0, 2)
    let change = try XCTUnwrap(InkChange.diff(from: saved, to: edited))
    let empty = InkChange(pages: [])
    func frame(_ n: Int, _ payload: InkPreviewFrame.Payload) -> InkPreviewFrame {
      .init(session: id, base: base, sequence: n, payload: payload)
    }
    try receiver.receive(frame(1, .cumulative(empty)))
    try receiver.receive(frame(3, .delta(change)))
    try receiver.receive(frame(2, .delta(change)))
    try receiver.receive(frame(4, .delta(change)))
    XCTAssertTrue(receiver.waiting)
    XCTAssertEqual(receiver.document, saved)
    try receiver.receive(frame(5, .cumulative(change)))
    try receiver.receive(frame(5, .end))
    try receiver.receive(.init(session: UUID(), base: base, sequence: 6, payload: .end))
    XCTAssertEqual(receiver.document, edited)
    XCTAssertFalse(receiver.waiting)
    let malformed = InkChange(pages: [
      .init(
        page: "p1", offset: 0, removed: ["s2"],
        inserted: [edited.pages[0].strokes[1]])
    ])
    XCTAssertThrowsError(try receiver.receive(frame(6, .delta(malformed))))
    XCTAssertEqual(receiver.document, edited)
    XCTAssertThrowsError(try change.applying(to: edited))
    try receiver.receive(
      .init(session: id, base: "wrong", sequence: 7, payload: .cumulative(change)))
    try receiver.receive(frame(8, .cumulative(change)))
    XCTAssertNil(receiver.document)
  }

  func testUnsupportedChanges() throws {
    let saved = try fixture()
    func unsupported(_ edit: (inout InkDocument) -> Void) {
      var next = saved
      edit(&next)
      XCTAssertNil(InkChange.diff(from: saved, to: next))
    }
    unsupported { $0.pages.append(.blank()) }
    unsupported { $0.pages[0].height += 1 }
    unsupported { $0.pages[0].pins.removeAll() }
    unsupported { $0.pages[0].boxes[0].text += "!" }
  }
}

extension InkPreviewTests {
  /// Simulate two gestures per second. Keep the inputs deterministic across
  /// platforms; only ciphertext contents (not length) depend on the nonce.
  func testTenMinutePayloadSizes() throws {
    let saved = try fixture()
    let base = VaultDisk.digest(try saved.encoded())
    let id = UUID()
    let key = SymmetricKey(size: .bits256)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    func sizes(_ payload: InkPreviewFrame.Payload, _ sequence: Int) throws -> [Int] {
      let frame = InkPreviewFrame(session: id, base: base, sequence: sequence, payload: payload)
      let raw = try encoder.encode(frame)
      let compressed = try (raw as NSData).compressed(using: .zlib) as Data
      var padded = compressed
      padded.append(Data(repeating: 0, count: (256 - compressed.count % 256) % 256))
      let sealed = try XCTUnwrap(AES.GCM.seal(padded, using: key).combined)
      return [raw.count, compressed.count, sealed.base64EncodedData().count]
    }

    var current = saved
    var samples = [[Int]]()
    var generator = UInt64(42)
    func jitter() -> Double {
      generator = generator &* 6_364_136_223_846_793_005 &+ 1
      return Double(generator >> 32) / Double(UInt32.max)
    }
    let templates = try InkExperiment.document(InkExperiment.drawing(count: 64)).pages[0].strokes
    for i in 1...1200 {
      let prior = current
      var stroke = templates[i % templates.count]
      stroke.id = String(format: "%032x", i)
      stroke.created += Double(i) / 2
      stroke.points = Array(stroke.points.prefix(12 + i % 53))
      for j in stroke.points.indices {
        stroke.points[j].x += jitter()
        stroke.points[j].y += jitter()
        stroke.points[j].force *= jitter()
      }
      current.pages[0].strokes.append(stroke)
      let change = try XCTUnwrap(InkChange.diff(from: prior, to: current))
      samples.append(try sizes(.delta(change), i))
      if [120, 600, 1200].contains(i) {
        let full = try XCTUnwrap(InkChange.diff(from: saved, to: current))
        XCTAssertEqual(try full.applying(to: saved), current)
        print(
          "INK_SIZE minute=\(i / 120) raw/zlib/padded-sealed-base64",
          try sizes(.cumulative(full), i))
      }
    }
    _ = try current.encoded()
    let prior = current
    var fragments = [InkDocument.Stroke]()
    for original in prior.pages[0].strokes.prefix(20) {
      var left = original
      var right = original
      left.id += "L"
      right.id += "R"
      left.points = Array(original.points.prefix(original.points.count / 2))
      right.points = Array(original.points.suffix(original.points.count / 2 - 1))
      fragments += [left, right]
    }
    current.pages[0].strokes.replaceSubrange(0..<20, with: fragments)
    let split = try XCTUnwrap(InkChange.diff(from: prior, to: current))
    XCTAssertEqual(try split.applying(to: prior), current)
    let splitSizes = try sizes(.delta(split), 1201)
    print("INK_SIZE split", splitSizes)
    samples.append(splitSizes)
    for percentile in [50, 95, 100] {
      let index = (samples.count * percentile + 99) / 100 - 1
      let values = (0..<3).map { column in samples.map { $0[column] }.sorted()[index] }
      print("INK_SIZE p\(percentile)", values)
    }
  }
}
