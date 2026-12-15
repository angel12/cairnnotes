import XCTest

@testable import Cairn

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

final class MarkdownTests: XCTestCase {
  @MainActor func testFormattingCommandAndPropertyReplacement() throws {
    let editor = EditorSession()
    let source = "🌲 hello"
    let selection = (source as NSString).range(of: "hello")
    #if os(macOS)
      editor.view.string = source
      editor.view.setSelectedRange(selection)
      let storage = try XCTUnwrap(editor.view.textStorage)
    #else
      editor.view.text = source
      editor.view.selectedRange = selection
      let storage = editor.view.textStorage
    #endif
    editor.wrap("==")
    XCTAssertEqual(storage.string, "🌲 ==hello==")
    let presentation = MarkdownPresentation()
    presentation.render(storage, mode: .formatted, selection: nil)
    let index = (storage.string as NSString).range(of: "hello").location
    XCTAssertNotNil(storage.attribute(.backgroundColor, at: index, effectiveRange: nil))
    presentation.render(storage, mode: .source, selection: nil)
    XCTAssertNil(storage.attribute(.backgroundColor, at: index, effectiveRange: nil))
    let header = "---\nstatus: done\n---\n"
    editor.insert(header, at: NSRange(location: 0, length: 0))
    XCTAssertEqual(storage.string, header + "🌲 ==hello==")
    editor.insert("---\n---\n", at: NSRange(location: 0, length: header.utf16.count))
    XCTAssertEqual(storage.string, "---\n---\n🌲 ==hello==")
  }

  @MainActor func testEditAndSwitch() throws {
    let source = "# Heading\r\n\r\n🏔️ **bold** and *italic* [[North/Camp|Camp]]\r\n"
    let session = EditorSession()
    let view = session.view
    let target = (source as NSString).range(of: "bold")
    #if os(macOS)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 500, height: 500), styleMask: .titled,
        backing: .buffered, defer: false)
      window.contentView = view
      window.makeFirstResponder(view)
      let storage = try XCTUnwrap(view.textStorage)
      view.string = source
      view.setSelectedRange(target)
    #else
      let window = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow)
      view.frame = window.bounds
      window.addSubview(view)
      defer { view.removeFromSuperview() }
      view.becomeFirstResponder()
      let storage = view.textStorage
      view.text = source
      view.selectedRange = target
    #endif
    func size(_ index: Int) -> CGFloat {
      (storage.attribute(.font, at: index, effectiveRange: nil) as? EditorFont)?.pointSize ?? -1
    }
    session.refresh()
    XCTAssertLessThan(size(0), 1)
    XCTAssertGreaterThan(size(2), size(target.location))
    XCTAssertGreaterThan(size(target.location - 1), 10)
    session.mode = .source
    session.refresh()
    XCTAssertGreaterThan(size(0), 10)
    XCTAssertEqual(size(2), size(target.location))
    session.mode = .formatted
    session.refresh()
    XCTAssertEqual(Data(storage.string.utf8), Data(source.utf8))
    let undo = try XCTUnwrap(view.undoManager)
    undo.removeAllActions()
    #if os(macOS)
      XCTAssertEqual(view.selectedRange(), target)
      view.insertText("fresh", replacementRange: target)
    #else
      XCTAssertEqual(view.selectedRange, target)
      view.insertText("fresh")
    #endif
    session.refresh()
    session.mode = .source
    session.refresh()
    let expected = Data(source.replacingOccurrences(of: "bold", with: "fresh").utf8)
    XCTAssertEqual(Data(storage.string.utf8), expected)
    let root = FileManager.default.temporaryDirectory
    let file = NoteFile(root: root, url: root.appending(path: UUID().uuidString + ".md"))
    try Data(source.utf8).write(to: file.url)
    defer { try? FileManager.default.removeItem(at: file.url) }
    try file.replace(Data(storage.string.utf8), expecting: Data(source.utf8))
    XCTAssertEqual(try file.read(), expected)
    undo.undo()
    XCTAssertEqual(Data(storage.string.utf8), Data(source.utf8))
  }

  @MainActor func testLiveMarkdown() {
    let storage = NSTextStorage(string: "**new")
    let renderer = MarkdownPresentation()
    renderer.render(storage, mode: .formatted, selection: nil)
    func markerSize() -> CGFloat {
      (storage.attribute(.font, at: 0, effectiveRange: nil) as? EditorFont)?.pointSize ?? -1
    }
    XCTAssertGreaterThan(markerSize(), 10)
    storage.replaceCharacters(in: NSRange(location: 5, length: 0), with: "**")
    renderer.render(storage, mode: .formatted, selection: nil)
    XCTAssertLessThan(markerSize(), 1)
    renderer.render(storage, mode: .formatted, selection: NSRange(location: 3, length: 0))
    XCTAssertGreaterThan(markerSize(), 10)
    renderer.render(storage, mode: .formatted, selection: nil)
    XCTAssertLessThan(markerSize(), 1)
    XCTAssertEqual(storage.string, "**new**")
  }
}

extension MarkdownTests {
  @MainActor func testLongFormattedNote() {
    let source = String(repeating: "## Café 🏔️\r\nA [[link]] and **bold**.\r\n", count: 5000)
    let storage = NSTextStorage(string: source)
    let renderer = MarkdownPresentation()
    let start = Date()
    renderer.render(storage, mode: .formatted, selection: nil)
    let first = Date()
    let edit = (source as NSString).range(of: "bold", options: .backwards)
    storage.replaceCharacters(in: edit, with: "edited")
    renderer.render(storage, mode: .formatted, selection: edit)
    print(
      "Formatted 220k. Initial \(first.timeIntervalSince(start)), edit \(Date().timeIntervalSince(first))"
    )
    XCTAssertEqual(
      storage.string, (source as NSString).replacingCharacters(in: edit, with: "edited"))
  }
}

extension MarkdownTests {
  @MainActor func testIncrementalStylesMatchFreshRender() {
    let renderer = MarkdownPresentation()
    let storage = NSTextStorage(string: "# First\n\n**bold**\n\n[[Alias|Name]]\n")
    renderer.render(storage, mode: .formatted, selection: NSRange(location: 10, length: 0))
    for (match, replacement) in [
      ("First", "First 🌲"), ("**bold**", "*italic*"), ("*italic*", "```\n*italic*"), ("```\n", ""),
      ("Name", "山"), ("山", "Camp"),
    ] {
      let range = (storage.string as NSString).range(of: match)
      storage.replaceCharacters(in: range, with: replacement)
      renderer.render(storage, mode: .formatted, selection: nil)
      let fresh = NSTextStorage(string: storage.string)
      MarkdownPresentation().render(fresh, mode: .formatted, selection: nil)
      XCTAssertTrue(
        storage.isEqual(to: fresh), "Mismatched attributes after inserting \(replacement)")
    }
  }
}
