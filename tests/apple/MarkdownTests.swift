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

  @MainActor func testOutlineRevealsNestedMatchesWithoutChangingSource() throws {
    let editor = EditorSession()
    let source = "# 🌲\r\n- outer\r\n  - child\r\n# Next\r\n%%hidden%%"
    #if os(macOS)
      editor.view.string = source
      let storage = try XCTUnwrap(editor.view.textStorage)
    #else
      editor.view.text = source
      let storage = editor.view.textStorage
    #endif
    editor.refresh()
    let folds = Set(noteStructure(source: source).compactMap(\.fold))
    let child = (source as NSString).range(of: "child")
    editor.liveSelection = child
    editor.applyOutline(folds, jump: nil, source: source)
    XCTAssertEqual(editor.presentation.folds.count, 3)
    func size() throws -> CGFloat {
      try XCTUnwrap(
        storage.attribute(.font, at: child.location, effectiveRange: nil) as? EditorFont
      ).pointSize
    }
    XCTAssertLessThan(try size(), 1)
    editor.reveal(child)
    XCTAssertEqual(editor.liveSelection, child)
    XCTAssertEqual(editor.presentation.folds.count, 1)
    XCTAssertGreaterThan(try size(), 1)
    XCTAssertEqual(Array(storage.string.utf8), Array(source.utf8))
    storage.replaceCharacters(in: child, with: "new")
    editor.refresh()
    XCTAssertTrue(editor.presentation.folds.isEmpty)
    editor.applyOutline(folds, jump: 0, source: source)
    XCTAssertTrue(editor.presentation.folds.isEmpty)
  }

  @MainActor func testReturnToRepeatedFootnote() throws {
    let editor = EditorSession()
    let source = "🌲 [^a] [^a] [^1]\n\n[^a]: Apple\n\n[^1]: Pear"
    #if os(macOS)
      editor.view.string = source
    #else
      editor.view.text = source
    #endif
    for label in ["a", "1"] {
      let text = source as NSString
      let range = text.range(
        of: "[^\(label)]", options: .backwards,
        range: text.lineRange(for: NSRange(location: 0, length: 0)))
      let back = try XCTUnwrap(editor.followFootnote(at: range.location + 1))
      XCTAssertEqual(editor.liveCaret, text.range(of: "[^\(label)]:").location)
      XCTAssertEqual(back, range)
      editor.reveal(back)
      XCTAssertEqual(editor.liveSelection, range)
    }
  }

  @MainActor func testFindRevealsCommentsWithoutEditorFocus() throws {
    let editor = EditorSession()
    let source = "%%secret%%"
    #if os(macOS)
      editor.view.string = source
      let storage = try XCTUnwrap(editor.view.textStorage)
    #else
      editor.view.text = source
      let storage = editor.view.textStorage
    #endif
    editor.refresh()
    editor.showMatch(NSRange(location: 2, length: 6))
    XCTAssertNotNil(storage.attribute(.backgroundColor, at: 2, effectiveRange: nil))
    XCTAssertGreaterThan(
      try XCTUnwrap(storage.attribute(.font, at: 2, effectiveRange: nil) as? EditorFont).pointSize,
      1)
    editor.showMatch(nil)
    XCTAssertNil(storage.attribute(.backgroundColor, at: 2, effectiveRange: nil))
  }

  func testFindRangesAndWrapping() {
    let source = "🌲 Bold\r\nbold e\u{301} 👩‍💻"
    let matches = NoteMatches(source, query: "bold", matchCase: false)
    XCTAssertEqual(
      matches.ranges, [NSRange(location: 3, length: 4), NSRange(location: 9, length: 4)])
    XCTAssertEqual(matches.index(from: matches.ranges[0], backwards: true), 1)
    XCTAssertEqual(matches.index(from: matches.ranges[1], backwards: false), 0)
    XCTAssertEqual(NoteMatches(source, query: "bold", matchCase: true).ranges, [matches.ranges[1]])
    XCTAssertTrue(NoteMatches(source, query: "", matchCase: false).ranges.isEmpty)
    XCTAssertTrue(NoteMatches(source, query: "👩", matchCase: false).ranges.isEmpty)
    XCTAssertEqual(NoteMatches(source, query: "é", matchCase: false).ranges.first?.length, 2)
  }

  func testBlockPropertiesAndTemplateMerge() throws {
    let header =
      "---\r\ntags: # keep\r\n  - 'trail/day'\r\n  - hike  # trip\r\nwhen: 2026-01-02T09:30\r\nx: 007\r\n---\r\n"
    var form = try Properties(header)
    XCTAssertEqual(form.fields.map(\.kind), [.tags, .dateTime, .text])
    XCTAssertEqual(try form.rendered(), header)
    form.fields[0].value = "trail/day, #peak"
    form.fields[1].value = "2026-01-02T20:10:05"
    XCTAssertEqual(
      try form.rendered(),
      header.replacingOccurrences(of: "hike", with: "\"peak\"")
        .replacingOccurrences(of: "09:30", with: "20:10:05"))
    form.fields[1].value = "2026-02-30T25:00"
    XCTAssertThrowsError(try form.rendered())
    form.fields[1].value = "2026-01-02T09:30"
    form.fields[0].value = "bad tag"
    XCTAssertThrowsError(try form.rendered())
    let note = header + "🌲 old end"
    let selection = (note as NSString).range(of: "old")
    let template = "---\nTags: [other]\naliases:\n  - Camp\n---\nNew"
    let (replacement, range) = try Properties.insertion(
      template: template, source: note, selection: selection)
    let merged = (note as NSString).replacingCharacters(in: range, with: replacement)
    XCTAssertEqual(
      merged,
      header.replacingOccurrences(of: "007", with: "007\r\naliases:\r\n  - Camp") + "🌲 New end")
    XCTAssertThrowsError(
      try Properties.insertion(
        template: template, source: note, selection: NSRange(location: 1, length: 5)))
    XCTAssertThrowsError(
      try Properties.insertion(
        template: "---\nx:\n  nested: value\n---\n", source: note, selection: selection))
  }

  @MainActor func testTableCellUndoAndConcurrentEdit() throws {
    let source = "🌲\r\n\r\n| Name | Link |\r\n| :--- | ---: |\r\n|  **山**  | [[Camp\\|Base]] |\r\n"
    let session = EditorSession()
    let view = session.view
    #if os(macOS)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 500, height: 500), styleMask: .titled,
        backing: .buffered, defer: false)
      window.contentView = view
      window.makeKeyAndOrderFront(nil)
      defer { window.orderOut(nil) }
      view.string = source
    #else
      let window = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow)
      view.frame = window.bounds
      window.addSubview(view)
      defer { view.removeFromSuperview() }
      view.text = source
      view.becomeFirstResponder()
    #endif
    let cell = try XCTUnwrap(markdownTableCell(source: source, table: 0, row: 1, column: 0))
    XCTAssertEqual(cell.text, "**山**")
    let edit = try XCTUnwrap(
      TableEdit(source: source, cell: cell, value: "A\\|B", table: 0, row: 1, column: 0))
    let undo = try XCTUnwrap(view.undoManager)
    undo.removeAllActions()
    XCTAssertTrue(edit.apply(to: session))
    let expected = source.replacingOccurrences(of: "**山**", with: "A\\|B")
    XCTAssertEqual(Data(session.liveText.utf8), Data(expected.utf8))
    XCTAssertFalse(edit.apply(to: session))
    undo.undo()
    XCTAssertEqual(Data(session.liveText.utf8), Data(source.utf8))
    let clear = try XCTUnwrap(
      TableEdit(source: source, cell: cell, value: "", table: 0, row: 1, column: 0))
    let patch = try XCTUnwrap(
      markdownTableChange(
        source: source, table: 0, byColumn: true, index: 1, action: .moveEarlier))
    let move = TableEdit(source: source, patch: patch)
    XCTAssertTrue(move.apply(to: session))
    XCTAssertTrue(session.liveText.contains("| [[Camp\\|Base]] |  **山**  |"))
    undo.undo()
    XCTAssertEqual(Data(session.liveText.utf8), Data(source.utf8))
    XCTAssertTrue(clear.apply(to: session))
    XCTAssertFalse(move.apply(to: session))
    XCTAssertEqual(session.liveText, source.replacingOccurrences(of: "**山**", with: ""))
  }

  @MainActor func testReplaceAllIsOneUndoAndStaleMatchesCannotWrite() throws {
    let source = "🌲 bold\r\n**BOLD** and bold"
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
    // The bar owns keyboard focus when the user presses Replace All.
    var buffer = source
    let delegate = SourceEditor.Delegate(
      .init(get: { buffer }, set: { buffer = $0 }), session: session)
    view.delegate = delegate
    defer { withExtendedLifetime(delegate) { view.delegate = nil } }
    #if os(macOS)
      window.makeKeyAndOrderFront(nil)
      defer { window.orderOut(nil) }
      let field = NSTextField()
      view.addSubview(field)
      window.makeFirstResponder(field)
    #else
      let field = UITextField()
      window.addSubview(field)
      defer { field.removeFromSuperview() }
      field.becomeFirstResponder()
    #endif
    let matches = NoteMatches(source, query: "bold", matchCase: false)
    let undo = try XCTUnwrap(view.undoManager)
    undo.removeAllActions()
    XCTAssertTrue(matches.replace(in: session, with: "草", all: true))
    XCTAssertEqual(storage.string, "🌲 草\r\n**草** and 草")
    XCTAssertEqual(buffer, storage.string)
    XCTAssertFalse(matches.replace(in: session, with: "stale", all: true))

    let secondLine = (storage.string as NSString).range(of: "**草** and 草")
    session.applyOutline([secondLine], jump: nil, source: storage.string)
    XCTAssertTrue(session.presentation.folds.contains(secondLine))
    undo.undo()
    XCTAssertEqual(Data(storage.string.utf8), Data(source.utf8))
    XCTAssertEqual(buffer, source)
    undo.redo()
    XCTAssertEqual(buffer, "🌲 草\r\n**草** and 草")
    undo.undo()
    XCTAssertEqual(buffer, source)
    session.reveal(target)
    XCTAssertTrue(matches.replace(in: session, with: "", all: false))
    XCTAssertEqual(storage.string, "🌲 \r\n**BOLD** and bold")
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
    func size(_ index: Int) throws -> CGFloat {
      try XCTUnwrap(storage.attribute(.font, at: index, effectiveRange: nil) as? EditorFont)
        .pointSize
    }
    session.refresh()
    XCTAssertLessThan(try size(0), 1)
    XCTAssertGreaterThan(try size(2), try size(target.location))
    XCTAssertGreaterThan(try size(target.location - 1), 10)
    session.mode = .source
    session.refresh()
    XCTAssertGreaterThan(try size(0), 10)
    XCTAssertEqual(try size(2), try size(target.location))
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

  @MainActor func testLiveMarkdown() throws {
    let storage = NSTextStorage(string: "**new")
    let renderer = MarkdownPresentation()
    renderer.render(storage, mode: .formatted, selection: nil)
    func markerSize() throws -> CGFloat {
      try XCTUnwrap(storage.attribute(.font, at: 0, effectiveRange: nil) as? EditorFont).pointSize
    }
    XCTAssertGreaterThan(try markerSize(), 10)
    storage.replaceCharacters(in: NSRange(location: 5, length: 0), with: "**")
    renderer.render(storage, mode: .formatted, selection: nil)
    XCTAssertLessThan(try markerSize(), 1)
    renderer.render(storage, mode: .formatted, selection: NSRange(location: 3, length: 0))
    XCTAssertGreaterThan(try markerSize(), 10)
    renderer.render(storage, mode: .formatted, selection: nil)
    XCTAssertLessThan(try markerSize(), 1)
    XCTAssertEqual(storage.string, "**new**")
  }

  @MainActor func testLongFormattedNote() {
    let source = String(repeating: "## Café 🏔️\r\nA [[link]] and **bold**.\r\n", count: 5000)
    let storage = NSTextStorage(string: source)
    let renderer = MarkdownPresentation()
    renderer.render(storage, mode: .formatted, selection: nil)
    let edit = (source as NSString).range(of: "bold", options: .backwards)
    storage.replaceCharacters(in: edit, with: "edited")
    renderer.render(storage, mode: .formatted, selection: edit)
    XCTAssertEqual(
      storage.string, (source as NSString).replacingCharacters(in: edit, with: "edited"))
  }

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
