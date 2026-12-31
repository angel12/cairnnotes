import XCTest

@testable import Cairn

final class EditorPreviewTests: XCTestCase {
  private static let png = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  )!

  private func index() throws -> VaultIndex {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let disk = VaultDisk(root: root, recoveryRoot: root.appending(path: ".recovery"))
    try disk.create("Note.md", data: Data("Note".utf8))
    try disk.create("Other.md", data: Data("Other".utf8))
    try disk.create("Art/one.png", data: Self.png)
    try disk.create("Art/two.png", data: Self.png)
    return try VaultIndex(disk)
  }

  /// `¦` marks the caret.
  private func find(_ marked: String, in index: VaultIndex = VaultIndex()) throws -> EditorPreview? {
    let caret = (marked as NSString).range(of: "¦", options: .literal)
    guard caret.location != NSNotFound else { throw VaultIssue("No caret") }
    return EditorPreview.find(
      in: (marked as NSString).replacingCharacters(in: caret, with: ""),
      selection: NSRange(location: caret.location, length: 0), path: "Note.md", index: index)
  }

  private func table(_ marked: String) throws -> EditorPreview.Table? {
    guard case .table(let table) = try find(marked) else { return nil }
    return table
  }

  private func callout(
    _ marked: String, in index: VaultIndex = VaultIndex()
  ) throws -> EditorPreview.Callout? {
    guard case .callout(let callout) = try find(marked, in: index) else { return nil }
    return callout
  }

  func testImageAtOrBesideTheCaret() throws {
    let index = try self.index()
    XCTAssertEqual(try find("![[Art/one.png]]¦", in: index), .image("Art/one.png"))
    XCTAssertEqual(try find("¦See ![alt](Art/one.png) now", in: index), .image("Art/one.png"))
    XCTAssertEqual(try find("![[one.png]]\n¦", in: index), .image("Art/one.png"))
    XCTAssertEqual(try find("¦\n![[one.png]]", in: index), .image("Art/one.png"))
    XCTAssertEqual(try find("😀 é ![[one.png]] and ![[two.png]]¦", in: index), .image("Art/two.png"))
    XCTAssertNil(try find("![[one.png]]\nNext¦", in: index))
    XCTAssertNil(try find("![[one.png]]\n\n¦", in: index))
  }

  func testOnlyLocalImageEmbedsPreview() throws {
    let index = try self.index()
    for text in [
      "![[Missing.png]]¦", "![x](https://example.com/one.png)¦", "[[one.png]]¦", "![[Other]]¦",
      "`![[one.png]]`¦", "```\n![[one.png]]¦\n```", "%%\n![[one.png]]¦\n%%",
      "---\nimage: \"![[one.png]]\"¦\n---\nBody",
    ] {
      XCTAssertNil(try find(text, in: index), text)
    }
  }

  func testTableAtEachLine() throws {
    let source = ["| A | B |", "| --- | --- |", "| 1 | **2** |", "| 3 | 4 |"]
    for (i, row) in [0, 0, 1, 2].enumerated() {
      for newline in ["\n", "\r\n"] {
        var lines = source
        lines[i] += "¦"
        let table = try self.table("Intro 😀\(newline)\(newline)" + lines.joined(separator: newline))
        XCTAssertEqual(table?.header, ["A", "B"])
        XCTAssertEqual(table?.rows.map(\.cells), [["1", "2"], ["3", "4"]])
        XCTAssertEqual(table?.caretRow, row)
        XCTAssertNil(table?.excerpt)
      }
    }
  }

  func testTableForms() throws {
    XCTAssertEqual(try table("| A | B |\n| --- | --- |\none¦")?.caretRow, 1)
    XCTAssertEqual(try table("`A` | B\n--- | ---\n1¦ | 2")?.header, ["A", "B"])
    XCTAssertEqual(try table("- Item\n\n    | A |\n    | - |\n    | 1¦ |")?.header, ["A"])
    XCTAssertEqual(try table("| A |\n| - |\n| 1 |\n¦")?.rows.count, 1)
  }

  func testPipesOutsideTables() throws {
    for text in [
      "<pre>\n\n| A |\n| - |\n| x¦ |\n\n</pre>\n\n| B |\n| - |\n| y |",
      "one | two¦", "| A | B |¦\n| 1 | 2 |", "```\n| A |\n| - |\n| 1¦ |\n```",
      "    | A |\n    | - |\n    | 1¦ |", "%%\n| A |\n| - |\n| 1¦ |\n%%",
      "<!--\n\n| A |\n| - |\n| 1¦ |\n\n-->", "| A |\n| - |\n| 1 |\n\nAfter¦",
    ] {
      XCTAssertNil(try find(text), text)
    }
  }

  func testLongTableKeepsTheEditedRow() throws {
    let rows = (1...100).map { "| \($0) |" + ($0 == 80 ? "¦" : "") }
    let table = try XCTUnwrap(self.table("| N |\n| - |\n" + rows.joined(separator: "\n")))
    XCTAssertEqual(table.caretRow, 80)
    XCTAssertEqual(table.rows.first?.cells, ["78"])
    XCTAssertEqual(table.rows.count, EditorPreview.Table.rowLimit)
    XCTAssertEqual(table.excerpt, "Rows 78–89 of 100")
    let wide = EditorPreview.Table(
      [Array(repeating: String(repeating: "x", count: 500), count: 20)], caretRow: 0)
    XCTAssertEqual(wide.header.count, EditorPreview.Table.columnLimit)
    XCTAssertEqual(wide.header[0].count, 161)
    XCTAssertEqual(wide.excerpt, "First 12 of 20 columns")
  }

  func testCallouts() throws {
    let first = try XCTUnwrap(callout("> [!WARNING]- **Wind**\n> Tie it *down*¦\n> now"))
    XCTAssertEqual(first.kind, "warning")
    XCTAssertEqual(String(first.title.characters), "Wind")
    XCTAssertEqual(String(first.text.characters), "Tie it down\nnow")
    XCTAssertFalse(first.literal)
    let mixed = String(repeating: "> <pre>\n> [!note] Literal\n> </pre>\n>\n", count: 10_000)
      + "> [!tip] Real\n> body¦"
    XCTAssertEqual(try callout(mixed)?.kind, "tip")
    XCTAssertEqual(try callout("> [!tip]¦").map { String($0.title.characters) }, "Tip")
    XCTAssertEqual(try callout("> [!tip]\n> Body\n¦")?.kind, "tip")
    XCTAssertEqual(try callout("> [!note]\n> > Inner¦")?.literal, true)
    for text in [
      "> <pre>\n> [!note] Literal\n> body¦\n> </pre>",
      ">     [!tip] Literal¦", "<pre>\n> [!note] Literal\n> body¦\n</pre>", "> Quote¦", "```\n> [!note]¦\n```",
      "> [!note]\nLazy¦", "[!note]¦",
    ] {
      XCTAssertNil(try find(text), text)
    }
  }

  func testCalloutLinksAreNotInteractive() throws {
    let callout = try XCTUnwrap(
      self.callout("> [!note] T\n> See [[Other]] and [web](https://example.com)¦", in: self.index()))
    XCTAssertEqual(String(callout.text.characters), "See Other and web")
    XCTAssertFalse(callout.text.runs.contains { $0.link != nil })
  }

  func testInvalidSelections() {
    for selection in [
      NSRange(location: NSNotFound, length: 0), NSRange(location: 99, length: 0),
      NSRange(location: 2, length: 99),
    ] {
      XCTAssertNil(
        EditorPreview.find(
          in: "> [!note]", selection: selection, path: "Note.md", index: VaultIndex()))
    }
    XCTAssertNil(
      EditorPreview.find(
        in: "", selection: NSRange(location: 0, length: 0), path: "Note.md", index: VaultIndex()))
  }
}
