import SwiftUI
import XCTest

@testable import Cairn

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

@MainActor final class LiveCursorTests: XCTestCase {
  private var session: EditorSession!
  private var model = ""
  private var cleanup: (() -> Void)?

  private var text: String {
    #if os(macOS)
      session.view.string
    #else
      session.view.text
    #endif
  }
  private var marks: [LiveMark] { session.view.subviews.compactMap { $0 as? LiveMark } }
  private var spans: [LiveHighlight] { session.view.subviews.compactMap { $0 as? LiveHighlight } }
  private func span(_ name: String) throws -> LiveHighlight {
    try XCTUnwrap(spans.first { $0.name == name })
  }
  private var scrollY: CGFloat {
    #if os(macOS)
      session.view.visibleRect.minY
    #else
      session.view.contentOffset.y
    #endif
  }

  private func settle() async throws {
    #if os(macOS)
      session.view.window?.contentView?.layoutSubtreeIfNeeded()
    #else
      session.view.superview?.layoutIfNeeded()
    #endif
    try await Task.sleep(for: .milliseconds(80))
  }

  override func setUp() async throws {
    session = EditorSession()
    model = ""
    let editor = SourceEditor(
      text: Binding(get: { "" }, set: { [weak self] in self?.model = $0 }), loadRevision: 0,
      editable: true, session: session, mode: .formatted)
    #if os(macOS)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: .titled,
        backing: .buffered, defer: false)
      window.contentView = NSHostingView(rootView: editor)
      window.makeKeyAndOrderFront(nil)
      cleanup = { window.orderOut(nil) }
      try await settle()
      XCTAssertTrue(window.makeFirstResponder(session.view))
    #else
      let window = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow)
      let controller = UIHostingController(rootView: editor)
      let host = try XCTUnwrap(controller.view)
      host.frame = window.bounds
      window.addSubview(host)
      cleanup = { host.removeFromSuperview() }
      try await settle()
      _ = session.view.becomeFirstResponder()
    #endif
  }

  override func tearDown() async throws {
    cleanup?()
    session = nil
  }

  func testFormattingSelectionPreservesTextAndUndo() async throws {
    session.insert("a 🌲 note")
    let undo = try XCTUnwrap(session.view.undoManager)
    undo.removeAllActions()
    session.liveSelection = NSRange(location: 2, length: 2)
    session.wrap("==")
    XCTAssertEqual(text, "a ==🌲== note")
    XCTAssertEqual(session.liveSelection, NSRange(location: 4, length: 2))
    try await settle()
    undo.undo()
    XCTAssertEqual(text, "a 🌲 note")
    XCTAssertEqual(model, text)
  }

  func testSelectionCountsTrackLiveReplacementWithoutEditing() async {
    let sample = "👩🏽‍💻 e\u{301}"
    let range = NSRange(location: 2, length: sample.utf16.count)
    session.insert("a " + sample)
    session.liveSelection = range
    session.refresh()
    await session.pendingCount?.value
    XCTAssertEqual(session.selectionCount, .init(words: 2, characters: 3))
    let replacement = String(repeating: "x", count: range.length)
    XCTAssertTrue(session.applyLiveText("a " + replacement, selection: range))
    await session.pendingCount?.value
    XCTAssertEqual(session.selectionCount, .init(words: 1, characters: range.length))
    session.liveSelection = NSRange(location: 0, length: 0)
    session.refresh()
    await session.pendingCount?.value
    XCTAssertNil(session.selectionCount)
    XCTAssertEqual(model, "a " + sample)
  }

  func testRemoteTextKeepsSelectionAndSkipsBinding() async throws {
    session.insert("Hello 😀 world")
    XCTAssertEqual(model, "Hello 😀 world")
    let caret = session.liveCaret
    XCTAssertEqual(caret, 14)

    XCTAssertTrue(
      session.applyLiveText(
        "Peer\nHello 😁 world", selection: NSRange(location: caret + 5, length: 0)))
    XCTAssertEqual(text, "Peer\nHello 😁 world")
    XCTAssertEqual(session.liveSelection, NSRange(location: 19, length: 0))
    XCTAssertEqual(model, "Hello 😀 world", "Remote text must not echo through the binding")

    // Out-of-range selections are clamped rather than trapping.
    XCTAssertTrue(session.applyLiveText("Peer", selection: NSRange(location: 90, length: 4)))
    XCTAssertEqual(text, "Peer")
    XCTAssertEqual(session.liveSelection, NSRange(location: 4, length: 0))
    XCTAssertFalse(session.liveComposing)
  }

  func testSnapshotTracksSelectedLineBetweenRemoteEdits() {
    session.insert("heading\nselected line\nend")
    session.liveSelection = NSRange(location: 10, length: 4)
    XCTAssertTrue(session.applyLiveText("new heading\nselected line\nnew ending"))
    XCTAssertEqual(session.liveSelection, NSRange(location: 14, length: 4))
  }

  func testSnapshotKeepsTypingAtTheSameText() {
    session.insert("hello world")
    session.liveSelection = NSRange(location: 6, length: 0)
    XCTAssertTrue(session.applyLiveText("🌲 hello world"))
    XCTAssertEqual(session.liveCaret, 9)
    session.insert("shared ")
    XCTAssertEqual(text, "🌲 hello shared world")
    XCTAssertEqual(model, text)
  }

  func testUndoSurvivesRemoteEditAfterLocalText() async throws {
    session.insert("local")
    let undo = try XCTUnwrap(session.view.undoManager)
    XCTAssertTrue(undo.canUndo)
    session.applyLiveText("local peer", selection: NSRange(location: 5, length: 0))
    XCTAssertTrue(undo.canUndo, "A remote edit after local text leaves the history usable")
    undo.undo()
    XCTAssertEqual(text, " peer", "Undo removes only the local typing")
  }

  func testUndoIsDroppedWhenRemoteEditShiftsLocalText() async throws {
    session.insert("local")
    let undo = try XCTUnwrap(session.view.undoManager)
    session.applyLiveText("peer local", selection: NSRange(location: 10, length: 0))
    XCTAssertFalse(undo.canUndo, "Stale undo ranges would rewrite the peer's text")
    session.insert("!")
    XCTAssertTrue(undo.canUndo)
    undo.undo()
    XCTAssertEqual(text, "peer local")
  }

  func testPeersDrawInEmptyNoteFollowTextAndClear() async throws {
    session.showPeers([LivePeer(id: "a", name: "Ada", offset: 0)])
    try await settle()
    XCTAssertEqual(marks.count, 1)
    let empty = try XCTUnwrap(marks.first)
    XCTAssertFalse(empty.isHidden)
    XCTAssertGreaterThan(empty.frame.height, 12)
    XCTAssertGreaterThan(empty.frame.width, 8)

    session.applyLiveText("one\ntwo\nthree", selection: NSRange(location: 0, length: 0))
    session.showPeers([
      LivePeer(id: "a", name: "Ada", offset: 1), LivePeer(id: "b", name: "Grace", offset: 9),
      LivePeer(id: "c", name: "Far", offset: 9_999),
    ])
    try await settle()
    XCTAssertEqual(marks.count, 3)
    let ada = try XCTUnwrap(marks.first { $0.name == "Ada" })
    let grace = try XCTUnwrap(marks.first { $0.name == "Grace" })
    let far = try XCTUnwrap(marks.first { $0.name == "Far" })
    XCTAssertTrue(ada === empty, "A known peer keeps its view")
    XCTAssertFalse(grace.isHidden)
    XCTAssertGreaterThan(grace.frame.minY, ada.frame.minY, "Third line sits below the first")
    XCTAssertGreaterThan(ada.frame.minX, 0)
    XCTAssertEqual(far.frame.minY, grace.frame.minY, "Offsets past the end clamp to the last line")

    let before = grace.frame.minY
    session.applyLiveText("zero\none\ntwo\nthree", selection: NSRange(location: 0, length: 0))
    session.showPeers([
      LivePeer(id: "a", name: "Ada", offset: 6), LivePeer(id: "b", name: "Grace", offset: 14),
    ])
    try await settle()
    XCTAssertEqual(marks.count, 2)
    XCTAssertGreaterThan(grace.frame.minY, before)

    session.showPeers([])
    XCTAssertTrue(marks.isEmpty)
  }

  func testRemoteEditAboveViewportHoldsVisibleText() async throws {
    let body = (0..<400).map { "Line \($0)" }.joined(separator: "\n")
    session.applyLiveText(body, selection: NSRange(location: 0, length: 0))
    try await settle()
    // Scroll into the middle, then work with whatever line really is on screen.
    #if os(macOS)
      session.view.scroll(CGPoint(x: 0, y: 3000))
      try await settle()
      let probe = CGPoint(x: session.view.bounds.midX, y: scrollY + 120)
      let visible = session.view.characterIndexForInsertion(at: probe)
    #else
      session.view.setContentOffset(CGPoint(x: 0, y: 3000), animated: false)
      try await settle()
      let probe = CGPoint(x: session.view.bounds.midX, y: scrollY + 240)
      let position = try XCTUnwrap(session.view.closestPosition(to: probe))
      let visible = session.view.offset(from: session.view.beginningOfDocument, to: position)
    #endif
    let target = NSRange(location: visible, length: 0)
    session.liveSelection = target
    try await settle()
    let start = scrollY
    XCTAssertGreaterThan(start, 500)
    XCTAssertGreaterThan(visible, 100)

    session.showPeers([LivePeer(id: "a", name: "Ada", offset: target.location)])
    try await settle()
    let mark = try XCTUnwrap(marks.first)
    XCTAssertFalse(mark.isHidden)
    let gap = mark.frame.minY - scrollY

    let added = "Peer A\nPeer B\nPeer C\n"
    let shift = added.utf16.count
    session.applyLiveText(
      added + body, selection: NSRange(location: target.location + shift, length: target.length))
    session.showPeers([LivePeer(id: "a", name: "Ada", offset: target.location + shift)])
    try await settle()
    XCTAssertEqual(session.liveSelection.location, target.location + shift)
    XCTAssertGreaterThan(scrollY, start + 20, "The viewport follows the text it was showing")
    XCTAssertEqual(mark.frame.minY - scrollY, gap, accuracy: 2, "Visible lines stay put")
  }

  func testSelectionCoversLinesRepositionsAndClears() async throws {
    session.applyLiveText("one\ntwo\nthree", selection: NSRange(location: 0, length: 0))
    session.showPeers([LivePeer(id: "a", name: "Ada", offset: 1, length: 9)])
    try await settle()
    XCTAssertEqual(marks.count, 1, "The caret flag stays with the selection")
    let ada = try span("Ada")
    XCTAssertFalse(ada.isHidden)
    guard ada.rects.count == 3 else {
      return XCTFail("One block per selected line: \(ada.rects)")
    }
    XCTAssertLessThan(ada.rects[0].minY, ada.rects[1].minY)
    XCTAssertLessThan(ada.rects[1].minY, ada.rects[2].minY)
    XCTAssertGreaterThan(ada.rects[0].minX, ada.rects[1].minX, "First line starts mid-word")
    XCTAssertTrue(ada.rects.allSatisfy { ada.frame.insetBy(dx: -1, dy: -1).contains($0) })
    let mark = try XCTUnwrap(marks.first)
    XCTAssertEqual(mark.frame.maxY, ada.rects[0].maxY, accuracy: 3, "Caret sits at the start")
    let subviews = session.view.subviews
    XCTAssertLessThan(
      try XCTUnwrap(subviews.firstIndex(of: ada)), try XCTUnwrap(subviews.firstIndex(of: mark)),
      "Selections draw under the name flags")

    // Narrowing to one word on the second line reuses the view.
    let second = ada.rects[1]
    session.showPeers([LivePeer(id: "a", name: "Ada", offset: 4, length: 3)])
    try await settle()
    XCTAssertTrue(try span("Ada") === ada)
    XCTAssertEqual(ada.rects.count, 1)
    let word = try XCTUnwrap(ada.rects.first)
    XCTAssertEqual(word.maxY, second.maxY, accuracy: 1)
    XCTAssertEqual(word.minX, second.minX, accuracy: 1)
    XCTAssertLessThan(word.width, second.width, "A full line runs on past its last word")

    // A remote line above moves the text; the next presence update follows it down.
    session.applyLiveText("zero\none\ntwo\nthree", selection: NSRange(location: 0, length: 0))
    session.showPeers([LivePeer(id: "a", name: "Ada", offset: 9, length: 3)])
    try await settle()
    XCTAssertEqual(ada.rects.count, 1)
    let moved = try XCTUnwrap(ada.rects.first)
    XCTAssertGreaterThan(moved.minY, word.minY + 4)
    XCTAssertEqual(moved.width, word.width, accuracy: 1, "Still exactly `two`")

    // Collapsing to a caret hides the selection but keeps the caret.
    session.showPeers([LivePeer(id: "a", name: "Ada", offset: 9)])
    try await settle()
    XCTAssertTrue(ada.isHidden)
    XCTAssertTrue(ada.rects.isEmpty)
    XCTAssertEqual(marks.count, 1)
    XCTAssertFalse(mark.isHidden)

    session.showPeers([])
    XCTAssertTrue(spans.isEmpty)
    XCTAssertTrue(marks.isEmpty)
  }

  func testSeveralPeersSelectIndependently() async throws {
    session.applyLiveText("alpha beta\ngamma delta", selection: NSRange(location: 0, length: 0))
    session.showPeers([
      LivePeer(id: "a", name: "Ada", offset: 0, length: 5),
      LivePeer(id: "b", name: "Grace", offset: 3, length: 12),
      LivePeer(id: "c", name: "Caret", offset: 2),
      LivePeer(id: "d", name: "Far", offset: 9_999, length: 5),
      LivePeer(id: "e", name: "Tail", offset: 17, length: 9_999),
    ])
    try await settle()
    XCTAssertEqual(marks.count, 5)
    XCTAssertEqual(spans.count, 4, "A bare caret needs no selection view")
    let ada = try span("Ada")
    let grace = try span("Grace")
    XCTAssertEqual(ada.rects.count, 1)
    XCTAssertEqual(grace.rects.count, 2, "Overlapping selections are each drawn in full")
    let first = try XCTUnwrap(ada.rects.first)
    XCTAssertTrue(first.intersects(try XCTUnwrap(grace.rects.first)))
    XCTAssertTrue(try span("Far").isHidden, "A selection past the end has nothing to cover")
    let tail = try span("Tail")
    XCTAssertEqual(tail.rects.count, 1, "An overlong selection clamps to the end of the note")
    XCTAssertEqual(
      try XCTUnwrap(tail.rects.first).maxY, try XCTUnwrap(grace.rects.last).maxY, accuracy: 1)
    XCTAssertNotEqual(LiveMark.color(for: "Ada"), LiveMark.color(for: "Grace"))

    // Dropping one peer leaves the others where they were.
    let kept = grace.rects
    session.showPeers([LivePeer(id: "b", name: "Grace", offset: 3, length: 12)])
    try await settle()
    XCTAssertEqual(spans.count, 1)
    XCTAssertEqual(grace.rects, kept)
    XCTAssertNil(ada.superview)
  }

  func testSelectionNeverSplitsACharacter() async throws {
    // a, 😀 (2 units), family emoji joined by ZWJ (8 units), é as e + combining accent, b.
    let note = "a😀👨‍👩‍👧e\u{301}b"
    XCTAssertEqual(note.utf16.count, 14)
    session.applyLiveText(note, selection: NSRange(location: 0, length: 0))
    session.showPeers([
      LivePeer(id: "whole", name: "Whole", offset: 1, length: 2),
      LivePeer(id: "half", name: "Half", offset: 2, length: 1),
      LivePeer(id: "family", name: "Family", offset: 3, length: 8),
      LivePeer(id: "joiner", name: "Joiner", offset: 5, length: 2),
      LivePeer(id: "accent", name: "Accent", offset: 12, length: 1),
      LivePeer(id: "letter", name: "Letter", offset: 11, length: 2),
    ])
    try await settle()
    for (part, all) in [("Half", "Whole"), ("Joiner", "Family"), ("Accent", "Letter")] {
      let piece = try span(part).rects
      let full = try span(all).rects
      XCTAssertEqual(full.count, 1, all)
      XCTAssertEqual(piece.count, 1, part)
      let selected = try XCTUnwrap(piece.first, part)
      let expected = try XCTUnwrap(full.first, all)
      XCTAssertEqual(selected.minX, expected.minX, accuracy: 0.5, part)
      XCTAssertEqual(selected.width, expected.width, accuracy: 0.5, part)
    }
    XCTAssertEqual(
      try XCTUnwrap(span("Whole").rects.first).maxX, try XCTUnwrap(span("Family").rects.first).minX,
      accuracy: 1,
      "Neighbouring characters meet without overlap")
  }

  func testSelectionLeavesTextAndUndoAlone() async throws {
    session.insert("local words")
    let undo = try XCTUnwrap(session.view.undoManager)
    session.showPeers([LivePeer(id: "a", name: "Ada", offset: 0, length: 5)])
    try await settle()
    let ada = try span("Ada")
    XCTAssertEqual(ada.rects.count, 1)
    XCTAssertEqual(text, "local words")
    XCTAssertEqual(model, "local words", "Drawing a selection is not an edit")
    XCTAssertEqual(session.liveSelection, NSRange(location: 11, length: 0))
    XCTAssertTrue(undo.canUndo)

    undo.undo()
    try await settle()
    XCTAssertEqual(text, "", "Undo removes the local typing and nothing else")
    XCTAssertTrue(ada.isHidden, "The selection has no text left to cover")
    XCTAssertEqual(marks.count, 1)

    undo.redo()
    try await settle()
    XCTAssertEqual(text, "local words")
    XCTAssertFalse(ada.isHidden)
    XCTAssertEqual(ada.rects.count, 1)
  }

  func testWholeNoteSelectionStaysInViewport() async throws {
    let body = (0..<2000).map { "Line \($0)" }.joined(separator: "\n")
    session.applyLiveText(body, selection: NSRange(location: 0, length: 0))
    session.showPeers([LivePeer(id: "a", name: "Ada", offset: 0, length: body.utf16.count)])
    try await settle()
    let ada = try span("Ada")
    XCTAssertFalse(ada.isHidden)
    XCTAssertLessThan(ada.rects.count, 800, "Only text near the viewport is measured")
    let top = try XCTUnwrap(ada.rects.first).minY

    #if os(macOS)
      session.view.scroll(CGPoint(x: 0, y: 20_000))
    #else
      session.view.setContentOffset(CGPoint(x: 0, y: 20_000), animated: false)
    #endif
    try await settle()
    try await settle()
    XCTAssertGreaterThan(scrollY, 5_000)
    XCTAssertGreaterThan(try XCTUnwrap(ada.rects.first).minY, top + 1_000)
    XCTAssertTrue(
      ada.rects.contains { $0.minY <= scrollY + 100 && $0.maxY >= scrollY + 100 },
      "Scrolling re-covers the text now on screen")
  }
}
