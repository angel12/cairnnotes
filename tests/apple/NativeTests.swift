import SwiftUI
import XCTest

@testable import Cairn

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

final class NativeTests: XCTestCase {
  @MainActor func testListReturnUsesNativeEditorAndUndo() throws {
    let session = EditorSession()
    let view = session.view
    let original = "- [x] Camp 🌲"
    var model = original
    let delegate = SourceEditor.Delegate(
      Binding(get: { model }, set: { model = $0 }), session: session)
    defer { withExtendedLifetime(delegate) {} }
    #if os(macOS)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 500, height: 500), styleMask: .titled,
        backing: .buffered, defer: false)
      window.contentView = view
      window.makeFirstResponder(view)
      view.string = original
      func pressReturn() { view.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
    #else
      let window = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow)
      view.frame = window.bounds
      window.addSubview(view)
      defer { view.removeFromSuperview() }
      view.becomeFirstResponder()
      view.text = original
      func pressReturn() { view.insertText("\n") }
    #endif
    view.delegate = delegate
    session.liveSelection = NSRange(location: original.utf16.count, length: 0)
    let undo = try XCTUnwrap(view.undoManager)
    undo.removeAllActions()
    pressReturn()
    let next = original + "\n- [ ] "
    XCTAssertEqual(session.liveText, next)
    XCTAssertEqual(model, next)
    XCTAssertEqual(session.liveCaret, next.utf16.count)
    undo.undo()
    XCTAssertEqual(session.liveText, original)
    undo.redo()
    XCTAssertEqual(session.liveText, next)
    session.liveSelection = NSRange(location: next.utf16.count, length: 0)
    pressReturn()
    XCTAssertEqual(session.liveText, original + "\n")
    XCTAssertEqual(model, session.liveText)
    session.mode = .source
    session.liveSelection = NSRange(location: original.utf16.count, length: 0)
    pressReturn()
    XCTAssertEqual(session.liveText, original + "\n\n")
    session.mode = .formatted
    let end = NSRange(location: original.utf16.count, length: 0)
    session.liveSelection = end
    session.insert("\n")
    XCTAssertEqual(session.liveText, original + "\n\n\n")
    session.liveSelection = NSRange(location: 6, length: 4)
    XCTAssertFalse(session.continueList(at: session.liveSelection))
    #if os(iOS)
      session.liveSelection = end
      XCTAssertFalse(delegate.textView(view, shouldChangeTextIn: end, replacementText: "\n"))
      XCTAssertEqual(session.liveText, next + "\n\n\n")
      XCTAssertEqual(model, session.liveText)
    #endif
  }

  @MainActor func testBlockEditsKeepNativeSelectionAndDelegateInSync() throws {
    let session = EditorSession()
    let view = session.view
    var model = ""
    let delegate = SourceEditor.Delegate(
      Binding(get: { model }, set: { model = $0 }), session: session)
    view.delegate = delegate
    defer { withExtendedLifetime(delegate) {} }
    session.insert("- Camp")
    #if os(macOS)
      view.doCommand(by: #selector(NSResponder.insertTab(_:)))
    #else
      XCTAssertTrue(session.indentLines(outdent: false, keyboard: true))
    #endif
    XCTAssertEqual(model, "  - Camp")
    XCTAssertEqual(session.liveCaret, 8)
    XCTAssertTrue(session.indentLines(outdent: false, keyboard: true))
    XCTAssertEqual(model, "  - Camp")
    XCTAssertTrue(session.indentLines(outdent: true, keyboard: true))
    XCTAssertEqual(model, "- Camp")
    session.insert("\n- ")
    for suffix in ["", "> quote"] {
      session.insert(suffix)
      XCTAssertTrue(session.indentLines(outdent: false, keyboard: true))
      XCTAssertEqual(model, "- Camp\n  - " + suffix)
      XCTAssertTrue(session.indentLines(outdent: true, keyboard: true))
    }
    session.insert("/task", at: NSRange(location: 7, length: model.utf16.count - 7))
    session.context.findOpen = true
    XCTAssertFalse(session.indentLines(outdent: false, keyboard: true))
    session.context.findOpen = false
    XCTAssertTrue(session.indentLines(outdent: false, keyboard: true))
    XCTAssertEqual(model, "- Camp\n- [ ] ")
    XCTAssertEqual(session.liveCaret, model.utf16.count)
    view.isEditable = false
    XCTAssertFalse(session.indentLines(outdent: false))
    XCTAssertEqual(session.liveText, model)
  }

  @MainActor func testImagePasteAfterTabRoundTrip() throws {
    let disk = try temporaryVault()
    let library = Library()
    library.root = disk.root
    let path = "A.md"
    let revision = library.editorRevision
    let embed = "![[Image.png]]"
    func show(_ path: String) -> EditorSession {
      library.navigate(path)
      let editor = EditorSession()
      editor.noteURL = disk.root.appending(path: path)
      editor.view.isEditable = true
      library.composer = editor
      return editor
    }
    let body = "---\ntags: []\n---\n# Heading\n"
    let caret = NSRange(location: body.utf16.count, length: 0)
    func complete(_ token: UUID) -> Bool {
      library.insertPastedImage(embed, at: path, revision: token, snapshot: body, selection: caret)
    }
    let detached = show(path)
    XCTAssertTrue(detached.applyLiveText(body))
    let other = show("B.md")
    XCTAssertTrue(other.applyLiveText(body))
    XCTAssertFalse(complete(revision))
    library.navigate(path)
    XCTAssertFalse(complete(revision))
    let reopened = show(path)
    XCTAssertFalse(complete(revision))
    XCTAssertTrue(reopened.applyLiveText(body, selection: NSRange(location: 0, length: 3)))
    XCTAssertFalse(complete(UUID()))
    reopened.view.isEditable = false
    XCTAssertFalse(complete(revision))
    reopened.view.isEditable = true
    XCTAssertTrue(complete(revision))
    XCTAssertEqual(reopened.liveText, body + embed)
    XCTAssertEqual(detached.liveText, body)
    XCTAssertEqual(other.liveText, body)
  }

  @MainActor func testFirstWordSurvivesStaleRedraw() async throws {
    let session = EditorSession()
    var model = ""
    var revision = 0
    func note(_ snapshot: String, mode: EditorMode) -> SourceEditor {
      SourceEditor(
        text: Binding(get: { snapshot }, set: { model = $0 }), loadRevision: revision,
        editable: true,
        session: session, mode: mode)
    }
    #if os(macOS)
      let host = NSHostingView(rootView: note("", mode: .formatted))
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 500, height: 500), styleMask: .titled,
        backing: .buffered, defer: false)
      window.contentView = host
      window.makeKeyAndOrderFront(nil)
      defer { window.orderOut(nil) }
    #else
      let window = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow)
      let controller = UIHostingController(rootView: note("", mode: .formatted))
      let host = try XCTUnwrap(controller.view)
      host.frame = window.bounds
      window.addSubview(host)
      defer { host.removeFromSuperview() }
    #endif
    func refresh(_ snapshot: String, mode: EditorMode) async throws {
      #if os(macOS)
        host.rootView = note(snapshot, mode: mode)
        host.layoutSubtreeIfNeeded()
      #else
        controller.rootView = note(snapshot, mode: mode)
        host.layoutIfNeeded()
      #endif
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertEqual(session.mode, mode, "The requested redraw must reach the native editor")
    }
    try await refresh("", mode: .formatted)
    let editor = session.view
    XCTAssertTrue(editor.isEditable)
    #if os(macOS)
      XCTAssertTrue(window.makeFirstResponder(editor))
    #else
      XCTAssertTrue(editor.becomeFirstResponder())
    #endif
    var expected = ""
    for letter in "Test" {
      expected.append(letter)
      session.insert(String(letter))
      XCTAssertEqual(model, expected)
      if letter == "T" {
        // A redraw queued before the first keystroke still has the empty snapshot.
        try await refresh("", mode: .source)
      }
      try await refresh(model, mode: .formatted)
      #if os(macOS)
        XCTAssertEqual(editor.string, expected)
        XCTAssertEqual(editor.selectedRange().location, expected.utf16.count)
      #else
        XCTAssertEqual(editor.text, expected)
        XCTAssertEqual(editor.selectedRange.location, expected.utf16.count)
      #endif
    }

    // Discarding edits must still reload the original empty file.
    revision += 1
    try await refresh("", mode: .formatted)
    #if os(macOS)
      XCTAssertEqual(editor.string, "")
    #else
      XCTAssertEqual(editor.text, "")
    #endif
  }

  func testVault() throws {
    let fixture = try XCTUnwrap(Bundle.main.resourceURL).appending(path: "Vault")
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.copyItem(at: fixture, to: dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = NoteFile(root: dir, url: dir.appending(path: "North/Camp.md"))
    let original = try file.read()
    XCTAssertEqual(try scan(root: dir.path).count, 5)
    XCTAssertEqual(try file.read(), original)
    let expected = Data("# Map\r\n\r\nVisit [[Camp]] and [[Welcome]].\r\n".utf8)
    try file.replace(expected, expecting: original)
    XCTAssertThrowsError(try file.replace(original, expecting: original))
    XCTAssertEqual(try file.read(), expected)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.url.path)
    XCTAssertThrowsError(try file.read())
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.url.path)
    XCTAssertEqual(try file.read(), expected)
    try FileManager.default.removeItem(at: file.url)
    XCTAssertThrowsError(try file.replace(original, expecting: expected))
    try FileManager.default.createSymbolicLink(
      at: file.url, withDestinationURL: dir.appending(path: "Welcome.md"))
    XCTAssertThrowsError(try file.read())
    XCTAssertThrowsError(try NoteFile.check(readable: false, download: nil))
    XCTAssertThrowsError(try NoteFile.check(readable: true, download: .notDownloaded))
    XCTAssertNoThrow(try NoteFile.check(readable: true, download: .current))
  }

  @MainActor func testLongNote() throws {
    let text = String(repeating: "## Café 🏔️\r\nA [[link]] and **bold**.\r\n", count: 5000)
    let range = (text as NSString).range(of: "Café", options: .backwards)
    let expected = (text as NSString).replacingCharacters(in: range, with: "東京🌲")
    let view = SourceEditor.makeSource()
    #if os(macOS)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 500, height: 500), styleMask: .titled,
        backing: .buffered, defer: false)
      window.contentView = view
      window.makeFirstResponder(view)
      XCTAssertEqual(view.accessibilityLabel(), "Markdown source")
      view.string = text
      view.setSelectedRange(range)
      view.setMarkedText(
        "とうきょう", selectedRange: NSRange(location: 5, length: 0), replacementRange: range)
      XCTAssertTrue(view.hasMarkedText())
      view.insertText("東京🌲", replacementRange: view.markedRange())
      XCTAssertEqual(Data(view.string.utf8), Data(expected.utf8))
      let caret = view.selectedRange()
      view.isEditable = false
      view.isEditable = true
      XCTAssertEqual(view.selectedRange(), caret)
      let undo = try XCTUnwrap(view.undoManager)
      view.breakUndoCoalescing()
      undo.removeAllActions()
      view.insertText("!", replacementRange: caret)
      undo.undo()
      XCTAssertEqual(Data(view.string.utf8), Data(expected.utf8))
    #else
      let window = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow)
      view.frame = window.bounds
      window.addSubview(view)
      defer { view.removeFromSuperview() }
      view.becomeFirstResponder()
      XCTAssertEqual(view.accessibilityLabel, "Markdown source")
      view.text = text
      view.selectedRange = range
      view.setMarkedText("とうきょう", selectedRange: NSRange(location: 5, length: 0))
      XCTAssertNotNil(view.markedTextRange)
      view.insertText("東京🌲")
      XCTAssertEqual(Data(view.text.utf8), Data(expected.utf8))
      let caret = view.selectedRange
      view.isEditable = false
      view.isEditable = true
      XCTAssertEqual(view.selectedRange, caret)
      view.becomeFirstResponder()
      let undo = try XCTUnwrap(view.undoManager)
      undo.removeAllActions()
      view.insertText("!")
      undo.undo()
      XCTAssertEqual(Data(view.text.utf8), Data(expected.utf8))
      XCTAssertTrue(undo.canRedo)
      SourceEditor.replaceExternalText(view, with: "remote")
      XCTAssertFalse(undo.canUndo)
      XCTAssertFalse(undo.canRedo)
      XCTAssertEqual(view.text, "remote")
    #endif
  }
}

#if os(iOS)
  private final class TestPhrase: UIDictationPhrase {
    override var text: String { "Trail journal" }
    override var alternativeInterpretations: [String]? { ["Trail journals"] }
  }

  extension NativeTests {
    @MainActor func testBlankNoteTapStartsEditing() throws {
      let window = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow)
      let editor = SourceEditor.makeSource()
      editor.frame = window.bounds
      window.addSubview(editor)
      defer { editor.removeFromSuperview() }
      let point = CGPoint(x: editor.bounds.midX, y: editor.bounds.midY)
      editor.isEditable = false
      editor.handleNoteTap(at: point)
      XCTAssertFalse(editor.isFirstResponder)
      editor.isEditable = true
      editor.activate = { _ in false }
      editor.handleNoteTap(at: point)
      XCTAssertTrue(editor.isFirstResponder)
      editor.insertText("First line")
      XCTAssertEqual(editor.text, "First line")
    }

    @MainActor func testExistingNoteTapRespectsLinkAndPlacesCaret() throws {
      let window = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow)
      let editor = SourceEditor.makeSource()
      editor.frame = window.bounds
      window.addSubview(editor)
      defer { editor.removeFromSuperview() }
      editor.text = "See [[Map]] today"
      editor.layoutIfNeeded()
      func tap(at offset: Int) throws {
        let position = try XCTUnwrap(editor.position(from: editor.beginningOfDocument, offset: offset))
        let rect = editor.caretRect(for: position)
        editor.handleNoteTap(at: CGPoint(x: rect.midX, y: rect.midY))
      }
      var activated: Int?
      editor.activate = { offset in
        activated = offset
        return (4..<11).contains(offset)
      }
      try tap(at: 7)
      XCTAssertEqual(activated, 7)
      XCTAssertFalse(editor.isFirstResponder)
      try tap(at: 2)
      XCTAssertEqual(activated, 2)
      XCTAssertTrue(editor.isFirstResponder)
      XCTAssertEqual(editor.selectedRange, NSRange(location: 2, length: 0))
    }

    @MainActor func testDictationResult() throws {
      let editor = SourceEditor.makeSource()
      let window = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow)
      window.addSubview(editor)
      defer { editor.removeFromSuperview() }
      editor.becomeFirstResponder()
      let input: UITextInput = editor
      guard input.insertDictationResult?([TestPhrase()]) != nil else {
        throw XCTSkip("This text input does not support dictation phrases")
      }
      XCTAssertEqual(editor.text, "Trail journal")
    }
  }
#endif
