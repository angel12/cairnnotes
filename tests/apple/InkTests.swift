import PencilKit
import XCTest

@testable import Cairn

final class InkTests: XCTestCase {
  #if os(iOS) && compiler(>=6.4)
    func testPencilKitEraser() throws {
      guard #available(iOS 27, *) else { throw XCTSkip("Requires PencilKit erasingPath") }
      let drawing = InkExperiment.drawing()
      let eraser = PKStrokePath(
        controlPoints: (0..<12).map { i in
          PKStrokePoint(
            location: CGPoint(x: 80, y: 10 + 12 * i), timeOffset: Double(i) / 120,
            size: CGSize(width: 26, height: 26), opacity: 1, force: 1, azimuth: 0, altitude: 1)
        }, creationDate: Date())
      let erased = drawing.erasingPath(eraser)
      let before = try InkExperiment.pixels(drawing)
      let after = try InkExperiment.pixels(erased)
      XCTAssertNotEqual(before, after)
      XCTAssertFalse(erased.strokes.isEmpty)
      let bytes = try InkExperiment.document(erased).encoded()
      let candidate = try InkExperiment.render(InkDocument.read(bytes))
      try InkExperiment.compare(PKDrawing(data: erased.dataRepresentation()), candidate)
    }
  #endif

  func testMacFixture() throws {
    let url = try XCTUnwrap(
      Bundle(for: InkTests.self).url(forResource: "Example", withExtension: "cairnink"))
    let document = try InkDocument.read(Data(contentsOf: url))
    let page = try XCTUnwrap(document.pages.first)
    XCTAssertEqual(page.boxes.first?.text, "Slope Δy / Δx")
    XCTAssertEqual(page.pins.first?.id, "diagram")
    XCTAssertEqual(page.strokes.map(\.id), ["s0", "s1", "s2"])
    try InkExperiment.compare(InkExperiment.drawing(), InkExperiment.render(document))
  }

  func testTwoSavesAndMaskedRendering() throws {
    _ = try InkExperiment.run()
  }

  func testRejectsInvalidDocuments() throws {
    let original = try InkExperiment.document(InkExperiment.drawing())
    func reject(_ change: (inout InkDocument) -> Void) throws {
      var copy = original
      change(&copy)
      let data = try JSONEncoder().encode(copy)
      XCTAssertThrowsError(try InkDocument.read(data))
      XCTAssertThrowsError(try copy.encoded())
    }
    try reject { $0.format = "future" }
    try reject { $0.pages = [] }
    try reject { $0.pages[0].pins[0].id = "s0" }
    try reject { $0.pages[0].pins[0].x = 321 }
    try reject { $0.pages[0].boxes[0].height = -1 }
    try reject { $0.pages[0].strokes[0].transform = [] }
    try reject { $0.pages[0].strokes[0].points[3].time = 0 }
    try reject { $0.pages[0].strokes[0].rgba = [0, 0, 0, 2] }
    XCTAssertThrowsError(try InkDocument.read(Data(count: InkDocument.byteLimit + 1)))
    XCTAssertThrowsError(try InkDocument.read(original.encoded().dropLast()))
  }

  func testUnchangedStrokeIdentityAfterReorder() throws {
    var document = try InkExperiment.document(InkExperiment.drawing())
    let original = document.pages[0].strokes
    document.pages[0].strokes.reverse()
    let reopened = try InkDocument.read(document.encoded())
    XCTAssertEqual(reopened.pages[0].strokes, Array(original.reversed()))
    XCTAssertEqual(reopened.pages[0].pins, document.pages[0].pins)
    XCTAssertEqual(reopened.pages[0].boxes, document.pages[0].boxes)
  }
}
