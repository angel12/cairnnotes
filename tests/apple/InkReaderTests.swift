import SwiftUI
import XCTest

@testable import Cairn

final class InkReaderTests: XCTestCase {
  private func sample() throws -> Data {
    let url = try XCTUnwrap(
      Bundle(for: InkReaderTests.self).url(forResource: "Example", withExtension: "cairnink"))
    return try Data(contentsOf: url)
  }

  private func vault() throws -> VaultDisk {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    return VaultDisk(root: root, recoveryRoot: root.appending(path: ".state"))
  }

  func testLocationAfterReorder() throws {
    var document = try InkDocument.read(sample())
    document.pages.insert(
      .init(id: "other", width: 500, height: 500, strokes: [], boxes: [], pins: []), at: 0)
    let expected = InkLocation(page: 1, point: CGPoint(x: 100, y: 45))
    XCTAssertEqual(document.location("^diagram"), expected)
    XCTAssertEqual(document.location("%5Ediagram"), expected)
    XCTAssertEqual(document.location("page=p1&y=45&x=100"), expected)
    XCTAssertEqual(document.location(nil), InkLocation())
    for bad in [
      "^deleted", "page=p1&x=NaN&y=45", "page=x&x=1&y=1", "page=p1&x=321&y=1",
      "page=p1&x=-1&y=1", "page=p1&x=10&y=1&x=3", "%zz", "page=p1&x=1",
    ] {
      XCTAssertEqual(document.location(bad), InkLocation(missing: true), bad)
    }
  }

  func testRenderOnWorker() async throws {
    let data = try sample()
    let image = try await Task.detached {
      _ = try inspectInk(data: data)
      let preview = try InkDocument.read(data).pages[0].preview()
      let crop = try InkDocument.Page.bitmap(
        preview.drawing, rect: CGRect(x: 10, y: 20, width: 100, height: 100), scale: 6)
      XCTAssertEqual(crop.width, 600)
      return preview.image
    }.value
    XCTAssertGreaterThan(image.width, 0)
    XCTAssertLessThanOrEqual(image.width, 4096)
  }

  @MainActor func testLinksFromEditorAndReader() async throws {
    let disk = try vault()
    let path = "Art/Curve notes.cairnink"
    let source = "Summary.md"
    let body =
      "🏔 [[Art/Curve notes.cairnink#^diagram|graph]] and [spot](Art/Curve%20notes.cairnink#page=p1&x=145&y=100)"
    let data = try sample()
    try disk.create(path, data: data)
    try disk.create(source, data: Data(body.utf8))
    let library = Library()
    library.index = try VaultIndex(disk)
    library.root = disk.root
    library.select(source)
    let index = library.index
    XCTAssertEqual(index.paths, [source])
    XCTAssertEqual(index.drawings, [path])
    XCTAssertNil(index.text[path])
    XCTAssertEqual(index.backlinks(path), [source])
    XCTAssertEqual(index.search("content:Slope"), [path])
    XCTAssertEqual(index.search("content:secondaryScale"), [])
    XCTAssertEqual(index.quickMatches("curve art"), [path])
    XCTAssertTrue(index.tree.contains { $0.children?.first?.id == path })
    XCTAssertFalse(index.warnings.contains { $0.contains(path) })
    let line = ReadingLine(body, index: index, path: source)
    XCTAssertEqual(String(line.text.characters), "🏔 graph and spot")
    XCTAssertEqual(
      Set(line.drawings.values.compactMap(\.fragment)), ["^diagram", "page=p1&x=145&y=100"])
    let embed = "![[Art/Curve notes.cairnink#^diagram|diagram]]"
    XCTAssertEqual(ReadingBlock.parse(embed, path: source, index: index), [.prose(embed)])
    let inline = ReadingLine("See " + embed, index: index, path: source)
    XCTAssertEqual(String(inline.text.characters), "See diagram")
    XCTAssertEqual(inline.drawings.values.first?.path, path)
    XCTAssertEqual(inline.drawings.values.first?.fragment, "^diagram")
    let links = try XCTUnwrap(index.links[source])
    XCTAssertEqual(links.count, 2)
    let view = NoteView(
      root: disk.root, url: disk.root.appending(path: source), path: source,
      library: library, sample: false, dirty: .constant(false))
    library.busy = true
    view.follow(links[0])
    XCTAssertEqual(library.selection, source)
    library.busy = false
    view.follow(links[0])
    XCTAssertEqual(library.selection, path)
    XCTAssertEqual(library.inkJump?.source, source)
    XCTAssertEqual(library.inkJump?.fragment, "^diagram")
    let previous = library.inkJump
    library.navigate(path, fragment: "^diagram")
    XCTAssertNotEqual(previous, library.inkJump)
    library.navigate(path, fragment: links[1].fragment)
    XCTAssertEqual(library.inkJump?.fragment, "page=p1&x=145&y=100")
    XCTAssertEqual(library.tabs, [source, path])
    // Closing a drawing after receiving remote strokes rescans the same file.
    // Preserve the link back to the source and the active sidebar query.
    let jump = try XCTUnwrap(library.inkJump)
    library.search = "curve"
    library.open(disk.root, select: path, preserveDrawingContext: true)
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while library.loading && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(library.loading)
    XCTAssertNil(library.error)
    XCTAssertEqual(library.inkJump, jump)
    XCTAssertEqual(library.search, "curve")
    library.navigate(source, fragment: "Heading")
    XCTAssertNil(library.inkJump)
    XCTAssertEqual(library.anchor, "Heading")
    XCTAssertEqual(try disk.file(path).read(), data)
  }

  func testAmbiguityAndUnsupportedFiles() throws {
    let disk = try vault()
    let valid = try sample()
    try disk.create("A/Demo.cairnink", data: valid)
    try disk.create("B/Demo.cairnink", data: valid)
    try disk.create("Demo.cairnink.md")
    try disk.create("Missing.cairnink.md")
    try disk.create("Broken.cairnink", data: Data("{}".utf8))
    let index = try VaultIndex(disk)
    XCTAssertTrue(index.warnings.contains { $0.contains("Broken.cairnink") })
    let links = noteLinks(
      source: "[[Demo.cairnink#^diagram]] [[Missing.cairnink]] [[A/Demo.cairnink]]")
    XCTAssertNil(index.target(links[0], from: "Summary.md"))
    XCTAssertNil(index.target(links[1], from: "Summary.md"))
    XCTAssertEqual(index.target(links[2], from: "Summary.md"), "A/Demo.cairnink")
    XCTAssertThrowsError(try disk.file("A/Demo.cairnink").read(limit: 8))
    XCTAssertThrowsError(try VaultIndex.readDrawing(disk.file("Broken.cairnink")))
    XCTAssertEqual(try disk.file("Broken.cairnink").read(), Data("{}".utf8))
  }
}
