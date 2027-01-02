import SwiftUI
import XCTest

@testable import Cairn

/// Two editable panes: one owner per note, separate saves and history, and moves that
/// either complete or change nothing.
final class PaneTests: XCTestCase {
  @MainActor private func window(
    _ names: [String] = ["A.md", "B.md", "C.md", "D.md"]
  ) throws -> (Library, VaultDisk) {
    let disk = try temporaryVault()
    for name in names { try disk.create(name, data: Data(name.utf8)) }
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(disk)
    let key = WorkspaceSettings.key(disk.root)
    addTeardownBlock { UserDefaults.standard.removeObject(forKey: key) }
    return (library, disk)
  }

  @MainActor private func edit(
    _ text: String, in path: String, _ library: Library, _ disk: VaultDisk,
    pipeline: DraftPipeline? = nil, done: @escaping (Data?) -> Void = { _ in }
  ) throws {
    library.stageDraft(
      pipeline ?? DraftPipeline(), disk: disk, path: path, original: try disk.file(path).read(),
      text: text
    ) { saved, _, _ in done(saved) }
  }

  @MainActor private func waitForOpen(_ library: Library) async throws {
    for _ in 0..<200 where library.loading { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertFalse(library.loading)
    XCTAssertNil(library.error)
  }

  /// What a refused move must leave alone.
  @MainActor private func state(_ library: Library) -> [String] {
    library.panes.map { "\($0.id) \($0.tabs) \($0.selection ?? "") \($0.trail)" }
      + [library.focusedPane.uuidString]
  }

  // MARK: Navigation

  @MainActor func testEachPaneKeepsItsOwnHistoryAndTabs() throws {
    let (library, _) = try window()
    library.navigate("A.md")
    library.navigate("B.md", fragment: "Lake")
    let left = library.focusedPane
    XCTAssertTrue(library.openBeside("C.md"))
    let right = library.focusedPane
    XCTAssertNotEqual(left, right)
    library.navigate("D.md")
    XCTAssertEqual(library.tabs, ["C.md", "D.md"])
    let other = try XCTUnwrap(library.panes.first { $0.id == left })
    library.travel(forward: false)
    XCTAssertEqual(library.selection, "C.md")
    let after = try XCTUnwrap(library.panes.first { $0.id == left })
    XCTAssertEqual(after.selection, "B.md")
    XCTAssertEqual(after.trail, other.trail)
    XCTAssertEqual(after.tabs, other.tabs)
    library.focusPane(left)
    library.cycleTab(1)
    XCTAssertEqual(library.selection, "A.md")
    XCTAssertEqual(library.panes.last?.selection, "C.md")
  }

  @MainActor func testOpeningANoteFromTheOtherPaneFocusesItsOwner() throws {
    let (library, _) = try window()
    library.navigate("A.md")
    library.openBeside("B.md")
    library.navigate("A.md", fragment: "Start")
    XCTAssertEqual(library.focusedPane, library.panes[0].id)
    XCTAssertEqual(library.anchor, "Start")
    XCTAssertEqual(library.openPaths, ["A.md", "B.md"])
    XCTAssertNil(library.panes[1].anchor)
    // A link followed from the unfocused pane opens there.
    library.navigate("C.md", from: "B.md")
    XCTAssertEqual(library.panes.map(\.selection), ["A.md", "C.md"])
    XCTAssertEqual(library.focusedPane, library.panes[1].id)
  }

  @MainActor func testBackPassesNotesShownInTheOtherPane() throws {
    let (library, _) = try window()
    for name in ["A.md", "B.md", "C.md"] { library.navigate(name) }
    library.openBeside("D.md")
    library.navigate("B.md")
    library.focusPane(library.panes[0].id)
    library.travel(forward: false)
    XCTAssertEqual(library.panes.map(\.selection), ["A.md", "B.md"])
    // The skipped visit is still there once the note is free again.
    library.closePane(library.panes[1].id)
    library.travel(forward: true)
    XCTAssertEqual(library.selection, "B.md")
    library.travel(forward: true)
    XCTAssertEqual(library.selection, "C.md")
    // With nowhere else to go back to, Back is unavailable and keeps its entries.
    library.openBeside("B.md")
    library.navigate("A.md")
    library.navigate("B.md")
    let right = library.focused
    XCTAssertEqual(right.trail.back.map(\.path), ["B.md", "A.md"])
    library.focusPane(library.panes[0].id)
    library.openBeside("A.md")
    XCTAssertTrue(library.canTravel(forward: false, in: library.panes[0]))
    library.panes[0].trail.back = [Visit(path: "A.md")]
    XCTAssertFalse(library.canTravel(forward: false, in: library.panes[0]))
    library.focusPane(library.panes[0].id)
    library.travel(forward: false)
    XCTAssertEqual(library.panes.map(\.selection), ["C.md", "A.md"])
    XCTAssertEqual(library.trail.back, [Visit(path: "A.md")])
  }

  // MARK: Saving

  @MainActor func testTwoDirtyNotesSaveSeparately() throws {
    let (library, disk) = try window()
    library.navigate("A.md")
    library.openBeside("B.md")
    try edit("first", in: "A.md", library, disk)
    try edit("second", in: "B.md", library, disk)
    XCTAssertEqual(library.draftText, "second")
    // Leaving B saves it. A is still being edited in its own pane.
    library.navigate("C.md")
    XCTAssertEqual(try disk.file("B.md").read(), Data("second".utf8))
    XCTAssertEqual(try disk.file("A.md").read(), Data("A.md".utf8))
    XCTAssertEqual(library.openNotes["A.md"]?.pending?.text, "first")
    XCTAssertTrue(library.dirty)
    XCTAssertFalse(library.canSync(disk.root, now: .now.advanced(by: .seconds(6))))
    XCTAssertTrue(library.autosave())
    XCTAssertFalse(library.dirty)
    XCTAssertEqual(try disk.file("A.md").read(), Data("first".utf8))
  }

  @MainActor func testClosingAWindowKeepsBothEdits() throws {
    let (library, disk) = try window()
    library.navigate("A.md")
    library.openBeside("B.md")
    try edit("mine A", in: "A.md", library, disk)
    try edit("mine B", in: "B.md", library, disk)
    // A changed elsewhere, so its edit becomes a draft. B must still be saved.
    try disk.file("A.md").replace(Data("theirs".utf8), expecting: disk.file("A.md").read())
    library.windowClosed()
    XCTAssertEqual(try disk.file("A.md").read(), Data("theirs".utf8))
    XCTAssertEqual(try disk.file("B.md").read(), Data("mine B".utf8))
    var warnings: [String] = []
    XCTAssertEqual(disk.drafts(warnings: &warnings).map(\.body), ["mine A"])
    let copy = try XCTUnwrap(try VaultIndex(disk).restored.first)
    XCTAssertEqual(try disk.file(copy).read(), Data("mine A".utf8))
  }

  @MainActor func testAFailedSaveInOnePaneDoesNotStopTheOther() throws {
    let (library, disk) = try window()
    library.navigate("A.md")
    library.openBeside("B.md")
    let file = try disk.file("A.md")
    let broken = VaultDisk(root: disk.root, recoveryRoot: file.url)
    try edit("unsaved", in: "A.md", library, broken)
    try file.replace(Data("external".utf8), expecting: file.read())
    try edit("second", in: "B.md", library, disk)
    XCTAssertFalse(library.autosave())
    XCTAssertEqual(try disk.file("B.md").read(), Data("second".utf8))
    XCTAssertEqual(library.openNotes["A.md"]?.pending?.text, "unsaved")
    // The healthy pane can still navigate. The failed one stays, and blocks a vault change.
    library.navigate("C.md")
    XCTAssertEqual(library.selection, "C.md")
    XCTAssertFalse(library.closePane(library.panes[0].id))
    let layout = library.layout(named: "Now")
    XCTAssertFalse(library.restore(layout, root: disk.root))
    library.open(disk.root)
    XCTAssertFalse(library.loading)
    XCTAssertEqual(library.panes.map(\.selection), ["A.md", "C.md"])
  }

  // MARK: Moving tabs

  @MainActor func testMovingTabsWithinAndBetweenPanes() throws {
    let (library, disk) = try window()
    for name in ["A.md", "B.md", "C.md"] { library.navigate(name) }
    let left = library.focusedPane
    try edit("moved", in: "C.md", library, disk)
    XCTAssertTrue(library.moveTab("C.md", from: left, to: nil))
    XCTAssertEqual(try disk.file("C.md").read(), Data("moved".utf8))
    XCTAssertEqual(library.panes.map(\.tabs), [["A.md", "B.md"], ["C.md"]])
    XCTAssertEqual(library.panes.map(\.selection), ["B.md", "C.md"])
    let right = library.focusedPane
    XCTAssertNotEqual(left, right)

    func drag(_ path: String, from pane: UUID) -> TabDrag {
      TabDrag(window: library.windowID, pane: pane, path: path)
    }
    XCTAssertTrue(library.drop(drag("A.md", from: left), in: right, before: "C.md"))
    XCTAssertEqual(library.panes.map(\.tabs), [["B.md"], ["A.md", "C.md"]])
    XCTAssertEqual(library.selection, "A.md")
    // Dropping to the right takes that tab's place.
    XCTAssertTrue(library.drop(drag("A.md", from: right), in: right, before: "C.md"))
    XCTAssertEqual(library.panes[1].tabs, ["C.md", "A.md"])

    let before = state(library)
    XCTAssertFalse(library.drop(nil, in: left))
    XCTAssertFalse(library.drop(TabDrag(window: UUID(), pane: right, path: "A.md"), in: left))
    XCTAssertFalse(library.drop(drag("Gone.md", from: right), in: left))
    library.busy = true
    XCTAssertFalse(library.drop(drag("A.md", from: right), in: left))
    library.busy = false
    XCTAssertEqual(state(library), before)

    // Moving the last tab out closes its pane.
    XCTAssertTrue(library.moveTab("B.md", from: left, to: right))
    XCTAssertFalse(library.isSplit)
    XCTAssertEqual(library.tabs, ["C.md", "A.md", "B.md"])
    XCTAssertEqual(library.selection, "B.md")
  }

  @MainActor func testAMoveThatCannotSaveChangesNeitherPane() throws {
    let (library, disk) = try window()
    library.navigate("A.md")
    library.navigate("B.md")
    library.openBeside("C.md")
    let (left, right) = (library.panes[0].id, library.panes[1].id)
    let file = try disk.file("C.md")
    try edit("local", in: "C.md", library, disk)
    try file.replace(Data("external".utf8), expecting: file.read())
    let before = state(library)
    // The moved note conflicts, and then the note it would replace does.
    XCTAssertFalse(library.moveTab("C.md", from: right, to: left))
    XCTAssertFalse(library.moveTab("B.md", from: left, to: right))
    XCTAssertEqual(state(library), before)
    XCTAssertNotNil(library.error)
    XCTAssertEqual(library.openNotes["C.md"]?.pending?.text, "local")
    XCTAssertEqual(library.index.drafts.map(\.body), ["local"])
  }

  @MainActor func testASingleNoteCannotBeSplitFromItself() throws {
    let (library, _) = try window()
    library.navigate("A.md")
    let before = state(library)
    XCTAssertFalse(library.openBeside("A.md"))
    XCTAssertEqual(state(library), before)
    XCTAssertNotNil(library.error)
  }

  @MainActor func testPinsLeadBothPanes() throws {
    let (library, _) = try window()
    library.navigate("A.md")
    library.navigate("B.md")
    library.togglePin("A.md")
    library.openBeside("C.md")
    XCTAssertEqual(library.panes.map(\.tabs), [["A.md", "B.md"], ["A.md", "C.md"]])
    library.togglePin("C.md")
    XCTAssertEqual(library.panes.map(\.tabs), [["A.md", "C.md", "B.md"], ["A.md", "C.md"]])
    library.moveTab("C.md", by: -1)
    XCTAssertEqual(library.pinnedTabs, ["C.md", "A.md"])
    XCTAssertEqual(library.panes.map { Array($0.tabs.prefix(2)) }, [["C.md", "A.md"], ["C.md", "A.md"]])
    library.togglePin("C.md")
    XCTAssertEqual(library.panes.map(\.tabs), [["A.md", "B.md"], ["A.md", "C.md"]])
    // Closing the only note of a split closes the pane when its pin is not free either.
    library.navigate("A.md")
    library.focusPane(library.panes[0].id)
    library.closeTab("B.md")
    XCTAssertFalse(library.isSplit)
    XCTAssertEqual(library.selection, "A.md")
  }

  // MARK: Sync and refresh

  @MainActor func testIncomingSyncMergesOnlyItsOwnNote() throws {
    let (library, disk) = try window(["A.md", "B.md"])
    let base = Data("one\ntwo\nthree".utf8)
    for name in ["A.md", "B.md"] {
      try disk.file(name).replace(base, expecting: disk.file(name).read())
    }
    library.navigate("A.md")
    library.openBeside("B.md")
    var saved: [String: Data] = [:]
    for name in ["A.md", "B.md"] {
      try edit("one\ntwo\nlocal " + name, in: name, library, disk) { saved[name] = $0 }
    }
    let incoming = Data("peer\ntwo\nthree".utf8)
    let note = library.note("A.md")
    note.incoming = ("A.md", base, incoming)
    note.installing = true
    try disk.file("A.md").replace(incoming, expecting: base)
    // While sync is writing A, only B may save.
    XCTAssertFalse(library.autosave())
    XCTAssertNil(saved["A.md"])
    XCTAssertEqual(saved["B.md"], Data("one\ntwo\nlocal B.md".utf8))
    XCTAssertTrue(library.isReceivingSync("A.md"))
    XCTAssertFalse(library.isReceivingSync("B.md"))
    note.installing = false
    XCTAssertTrue(library.autosave())
    XCTAssertEqual(try disk.file("A.md").read(), Data("peer\ntwo\nlocal A.md".utf8))
    XCTAssertEqual(saved["A.md"], Data("peer\ntwo\nlocal A.md".utf8))
    XCTAssertFalse(library.dirty)
  }

  @MainActor func testOtherPaneFollowsRenamesAndDeletions() throws {
    let (library, _) = try window()
    library.navigate("A.md")
    library.navigate("B.md")
    library.openBeside("C.md")
    library.updateOtherPanes(
      documents: ["A.md", "New.md", "C.md"], follow: { $0 == "B.md" ? "New.md" : $0 })
    XCTAssertEqual(library.panes[0].tabs, ["A.md", "New.md"])
    XCTAssertEqual(library.panes[0].selection, "New.md")
    XCTAssertEqual(library.panes[0].trail.current?.path, "New.md")
    XCTAssertEqual(library.selection, "C.md")
    library.updateOtherPanes(documents: ["A.md", "C.md"], follow: { $0 })
    XCTAssertEqual(library.panes[0].selection, "A.md")
    library.updateOtherPanes(documents: ["C.md"], follow: { $0 })
    XCTAssertFalse(library.isSplit)
    XCTAssertEqual(library.selection, "C.md")
  }

  @MainActor func testReloadKeepsTheOtherPanesEditorUnlessItsNoteChanged() async throws {
    let (library, disk) = try window()
    library.navigate("A.md")
    library.openBeside("B.md")
    let (left, right) = (library.panes[0].editorRevision, library.panes[1].editorRevision)
    try disk.create("New.md")
    library.open(disk.root, select: "B.md")
    try await waitForOpen(library)
    XCTAssertEqual(library.panes.map(\.editorRevision), [left, right])
    try disk.file("A.md").replace(Data("changed".utf8), expecting: disk.file("A.md").read())
    library.open(disk.root, select: "B.md")
    try await waitForOpen(library)
    XCTAssertEqual(library.panes.map(\.selection), ["A.md", "B.md"])
    XCTAssertNotEqual(library.panes[0].editorRevision, left)
    XCTAssertEqual(library.panes[1].editorRevision, right)
    // Asking for the other pane's note focuses that pane.
    library.open(disk.root, select: "A.md")
    try await waitForOpen(library)
    XCTAssertEqual(library.panes.map(\.selection), ["A.md", "B.md"])
    XCTAssertEqual(library.focusedPane, library.panes[0].id)
    // Another vault starts with one pane.
    let (_, second) = try window(["Z.md"])
    library.open(second.root)
    try await waitForOpen(library)
    XCTAssertEqual(library.panes.map(\.selection), ["Z.md"])
    XCTAssertEqual(library.openNotes.count, 0)
  }

  @MainActor func testAnotherWindowSeesBothPanes() throws {
    let (library, disk) = try window()
    library.navigate("A.md")
    library.openBeside("B.md")
    let other = Library()
    other.root = disk.root
    XCTAssertTrue(other.openElsewhere("A.md"))
    XCTAssertTrue(other.openElsewhere("B.md"))
    XCTAssertFalse(other.openElsewhere("C.md"))
    library.windowClosed()
    XCTAssertFalse(other.openElsewhere("A.md"))
  }

  @MainActor func testATodoIsCheckedThroughTheUnfocusedEditor() throws {
    let (library, disk) = try window()
    let body = "- [ ] Pack\n"
    try disk.file("A.md").replace(Data(body.utf8), expecting: disk.file("A.md").read())
    library.index = try VaultIndex(disk)
    library.navigate("A.md")
    library.openBeside("B.md")
    let session = EditorSession()
    XCTAssertTrue(session.applyLiveText(body))
    let pipeline = DraftPipeline()
    let delegate = SourceEditor.Delegate(
      Binding(
        get: { "" },
        set: { try? self.edit($0, in: "A.md", library, disk, pipeline: pipeline) }),
      session: session)
    session.view.delegate = delegate
    library.note("A.md").composer = session
    let todo = try XCTUnwrap(library.index.todos(note: "A.md")?.items.first)
    try library.toggle(todo)
    XCTAssertEqual(session.liveText, "- [x] Pack\n")
    XCTAssertEqual(try disk.file("A.md").read(), Data("- [x] Pack\n".utf8))
    XCTAssertEqual(library.selection, "B.md")
  }

  #if os(macOS)
    @MainActor func testSplitEditorsIsolateUndoAndHoldSyncDuringComposition() throws {
      let (library, disk) = try window()
      library.navigate("A.md")
      library.openBeside("B.md")
      let host = NSWindow()
      let a = EditorSession(), b = EditorSession()
      let delegates = [a, b].map { SourceEditor.Delegate(.constant(""), session: $0) }
      defer { withExtendedLifetime(delegates) {} }
      for delegate in delegates {
        delegate.session.view.delegate = delegate
        host.contentView?.addSubview(delegate.session.view)
      }
      let first = try XCTUnwrap(a.view.undoManager)
      let second = try XCTUnwrap(b.view.undoManager)
      XCTAssertFalse(first === second)
      first.registerUndo(withTarget: a) { _ in }
      second.removeAllActions()
      XCTAssertTrue(first.canUndo)
      library.note("A.md").composer = a
      let later = ContinuousClock.now.advanced(by: .seconds(10))
      XCTAssertTrue(library.canSync(disk.root, now: later))
      a.view.setMarkedText("文", selectedRange: NSRange(location: 1, length: 0),
        replacementRange: NSRange(location: 0, length: 0))
      XCTAssertTrue(a.liveComposing)
      XCTAssertFalse(library.canSync(disk.root, now: later))
    }
  #endif

  // MARK: Layouts

  @MainActor func testNamedLayoutsRestoreSplitsAndSidebar() throws {
    let (library, disk) = try window()
    library.navigate("A.md")
    library.navigate("B.md", fragment: "Lake")
    library.openBeside("C.md")
    library.focusPane(library.panes[0].id)
    library.stacked = true
    library.columns = .detailOnly
    var settings = WorkspaceSettings()
    settings.layouts = [library.layout(named: "Trip")]
    let key = WorkspaceSettings.key(disk.root)
    UserDefaults.standard.set(try JSONEncoder().encode(settings), forKey: key)
    WorkspaceSettings.moved(["C.md": "D.md"], root: disk.root)
    let saved = WorkspaceSettings.decode(try XCTUnwrap(UserDefaults.standard.data(forKey: key)))
    let layout = try XCTUnwrap(saved.layouts.first)

    library.closePane(library.panes[1].id)
    library.navigate("C.md")
    library.stacked = false
    library.columns = .all
    XCTAssertTrue(library.restore(layout, root: disk.root))
    XCTAssertEqual(library.panes.map(\.selection), ["B.md", "D.md"])
    XCTAssertEqual(library.panes.map(\.tabs), [["A.md", "B.md"], ["D.md"]])
    XCTAssertEqual(library.focusedPane, library.panes[0].id)
    XCTAssertEqual(library.anchor, "Lake")
    XCTAssertEqual(library.trail.back, [Visit(path: "A.md")])
    XCTAssertTrue(library.stacked)
    XCTAssertEqual(library.columns, .detailOnly)

    // With one pane's notes gone, the other fills the window.
    let partial = layout.available(in: ["D.md"])
    XCTAssertNil(partial.panes)
    XCTAssertEqual(partial.selection, "D.md")
  }

  @MainActor func testMissingSelectionDoesNotStealOtherPanesPin() throws {
    let (library, disk) = try window()
    library.navigate("C.md")
    library.navigate("A.md")
    library.openBeside("B.md")
    library.togglePin("B.md")
    let layout = library.layout(named: "Pinned")
    try FileManager.default.removeItem(at: disk.root.appending(path: "A.md"))
    library.index = try VaultIndex(disk)
    XCTAssertTrue(library.restore(layout, root: disk.root))
    XCTAssertEqual(library.panes.map(\.selection), ["C.md", "B.md"])
  }

  @MainActor func testOlderLayoutKeepsItsReferencePane() throws {
    let (library, disk) = try window()
    let json = #"{"name":"Old","tabs":["A.md","B.md"],"selection":"B.md","reference":"C.md","query":""}"#
    let layout = try JSONDecoder().decode(SavedLayout.self, from: Data(json.utf8))
    library.navigate("C.md")
    library.openBeside("D.md")
    library.columns = .detailOnly
    XCTAssertTrue(library.restore(layout, root: disk.root))
    XCTAssertEqual(library.panes.map(\.selection), ["B.md"])
    XCTAssertEqual(library.tabs, ["A.md", "B.md"])
    XCTAssertEqual(library.reference, "C.md")
    XCTAssertTrue(library.trail.back.isEmpty)
    XCTAssertEqual(library.columns, .detailOnly)
    // Splitting turns the reference into an editor.
    library.split(stacked: false)
    XCTAssertEqual(library.panes.map(\.selection), ["B.md", "C.md"])
    XCTAssertNil(library.reference)
  }

  @MainActor func testRestoringDrawingDoesNotInheritBackLink() throws {
    let (library, disk) = try window(["A.md", "Map.cairnink"])
    library.navigate("A.md")
    library.navigate("Map.cairnink")
    XCTAssertEqual(library.inkJump?.source, "A.md")
    let layout = SavedLayout(name: "Map", tabs: ["Map.cairnink"], selection: "Map.cairnink",
      reference: nil, query: "")
    XCTAssertTrue(library.restore(layout, root: disk.root))
    XCTAssertEqual(library.selection, "Map.cairnink")
    XCTAssertNil(library.inkJump?.source)
  }

  func testArrangementAdaptsToTheWindow() {
    func choose(_ width: CGFloat, compact: Bool = false, short: Bool = false, stacked: Bool = false)
      -> PaneArrangement
    {
      .choose(width: width, compact: compact, short: short, stacked: stacked)
    }
    XCTAssertEqual(choose(900), .columns)
    XCTAssertEqual(choose(900, stacked: true), .rows)
    XCTAssertEqual(choose(900, short: true, stacked: true), .columns)
    XCTAssertEqual(choose(500), .rows)
    XCTAssertEqual(choose(500, short: true), .single)
    XCTAssertEqual(choose(900, compact: true), .single)
  }
}
