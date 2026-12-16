import XCTest

@testable import Cairn

/// #129: moving a card without dragging, and building only visible cards.
final class CanvasEditorTests: XCTestCase {
  private func canvas(_ json: String) throws -> NoteFile {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let disk = VaultDisk(root: root, recoveryRoot: root.appending(path: ".state"))
    try disk.create("Board.canvas", data: Data(json.utf8))
    return try disk.file("Board.canvas")
  }

  func testMoveCardByStepKeepsUnknownFields() throws {
    let file = try canvas(
      #"{"nodes":[{"id":"a","type":"text","text":"A","x":10,"y":20,"width":100,"height":50,"custom":"keep"},"#
        + #"{"id":"b","type":"text","text":"B","x":300,"y":0,"width":100,"height":50}],"#
        + #""edges":[],"extra":{"plugin":true}}"#)
    var buffer = try CanvasBuffer(file: file)
    try buffer.move("a", by: 20, 0)
    try buffer.move("a", by: 0, -40)
    try buffer.move("missing", by: 5, 5)
    let moved = try XCTUnwrap(buffer.scene.cards.first { $0.id == "a" })
    XCTAssertEqual([moved.x, moved.y], [30, -20])
    XCTAssertEqual(buffer.scene.cards.first { $0.id == "b" }.map { [$0.x, $0.y] }, [300, 0])
    try buffer.save()

    let saved = try XCTUnwrap(
      JSONSerialization.jsonObject(with: file.read()) as? [String: Any])
    let nodes = try XCTUnwrap(saved["nodes"] as? [[String: Any]])
    let a = try XCTUnwrap(nodes.first { $0["id"] as? String == "a" })
    XCTAssertEqual(a["x"] as? Int, 30)
    XCTAssertEqual(a["y"] as? Int, -20)
    XCTAssertEqual(a["custom"] as? String, "keep")
    XCTAssertEqual((saved["extra"] as? [String: Any])?["plugin"] as? Bool, true)
  }

  func testMoveClampsToCanvasBounds() throws {
    let file = try canvas(
      #"{"nodes":[{"id":"a","type":"text","text":"A","x":9999990,"y":0,"width":10,"height":10}],"edges":[]}"#)
    var buffer = try CanvasBuffer(file: file)
    try buffer.move("a", by: 100, 0)
    XCTAssertEqual(buffer.scene.cards.first?.x, 10_000_000)
  }

  func testOnlyVisibleCardsAreBuilt() {
    let cards = (0..<2_000).map { i in
      CanvasCard(
        id: "\(i)", kind: "text", caption: "", color: "", x: Int32(i % 50) * 300,
        y: Int32(i / 50) * 200, width: 250, height: 160)
    }
    let visible = CanvasCard.visible(cards, in: CGRect(x: 0, y: 0, width: 1200, height: 800))
    XCTAssertEqual(visible.count, 16)
    XCTAssertEqual(visible.first?.id, "0")
    XCTAssertEqual(visible.map(\.id), visible.map(\.id).sorted { Int($0) ?? 0 < Int($1) ?? 0 })
  }
}
