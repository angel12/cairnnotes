import XCTest

@testable import Cairn

final class BlockEditTests: XCTestCase {
  func testShiftSelectionKeepsUnicodeLineEndingsAndExcludesNextLine() throws {
    let source = "🌲 One\r\n\tTwo\r\nThree"
    let end = (source as NSString).range(of: "Three").location
    let selection = NSRange(location: 2, length: end - 2)
    let edit = try XCTUnwrap(BlockEdit.indent(source, selection: selection, outdent: false))
    let changed = (source as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
    XCTAssertEqual(changed, "  🌲 One\r\n  \tTwo\r\nThree")
    XCTAssertEqual(edit.selection, NSRange(location: 4, length: end))
    let back = try XCTUnwrap(BlockEdit.indent(changed, selection: edit.selection, outdent: true))
    XCTAssertEqual(
      (changed as NSString).replacingCharacters(in: back.range, with: back.replacement), source)
    XCTAssertEqual(back.selection, selection)
  }

  func testCaretIndentation() throws {
    let start = NSRange(location: 0, length: 0)
    XCTAssertEqual(BlockEdit.indent("", selection: start, outdent: false)?.replacement, "  ")
    XCTAssertNil(BlockEdit.indent("Plain", selection: start, outdent: true))
    let tab = try XCTUnwrap(BlockEdit.indent("\t- item", selection: start, outdent: true))
    XCTAssertEqual(tab.replacement, "- item")
    XCTAssertEqual(tab.selection, start)
  }

  func testSlashOnlyAtStandaloneProseLine() throws {
    let tables = String(repeating: "| 🌲 |\n| --- |\n| x |\n\n", count: 100)
    for body in [
      tables + "| A |\n| --- |\n/task",
      "| A | B |\n| --- | --- |\n/task", "<pre>\n/task\n</pre>", "Intro\u{2028}/task",
      "/task\u{2028}extra", "text /task", "https://",
      "/unknown",
      "```\n/task", "%%\n/task\n%%", "---\n/task\n---",
    ] {
      let range = (body as NSString).range(of: "/task")
      let caret = range.location == NSNotFound ? body.utf16.count : NSMaxRange(range)
      XCTAssertNil(SlashBlock.request(body, selection: NSRange(location: caret, length: 0)), body)
    }
    let prose = tables + "/task"
    XCTAssertNotNil(
      SlashBlock.request(prose, selection: NSRange(location: prose.utf16.count, length: 0)))
    let body = "🌲\r\n\r\n/tabl"
    let selection = NSRange(location: body.utf16.count, length: 0)
    let request = try XCTUnwrap(SlashBlock.request(body, selection: selection))
    XCTAssertEqual(request.matches, [.table])
    let edit = SlashBlock.table.edit(body, range: request.range)
    let result = (body as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
    XCTAssertEqual(markdownTables(source: result).tables.count, 1)
    XCTAssertEqual(result.components(separatedBy: "\r\n").count, 5)
    let row = try XCTUnwrap(result.range(of: "|   |   |"))
    XCTAssertEqual(edit.selection.location, NSRange(row, in: result).location + 2)
    XCTAssertNil(SlashBlock.request(body + "tail", selection: selection))
    let adjacent = "- item\r/table\nNext"
    let command = (adjacent as NSString).range(of: "/table")
    let table = SlashBlock.table.edit(adjacent, range: command)
    let inserted = (adjacent as NSString).replacingCharacters(in: command, with: table.replacement)
    XCTAssertEqual(markdownTables(source: inserted).tables.first?.count, 2)
    XCTAssertTrue(inserted.hasSuffix("\n\nNext"))
  }
}
