import SwiftUI
import XCTest

@testable import Cairn

final class TodoTests: XCTestCase {
  private func seed() throws -> VaultDisk {
    let disk = try temporaryVault()
    try disk.create("Inbox.md", data: Data("# Now\n- [ ] ☕ Buy beans\r\n- [x] Call [[Ana]]\n".utf8))
    try disk.create("Work/Plan.md", data: Data("- [ ] Draft\n  - [ ] Review\n".utf8))
    try disk.create("Work/Deep/Log.md", data: Data("- [ ] Ship\n".utf8))
    try disk.create("Workshop.md", data: Data("- [ ] Sand\n".utf8))
    try disk.create("Templates/Day.md", data: Data("- [ ] Template\n".utf8))
    try disk.create("Plain.md", data: Data("No tasks\n".utf8))
    return disk
  }

  @MainActor private func library(_ disk: VaultDisk, select path: String? = nil) throws -> Library {
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(disk)
    if let path { library.navigate(path) }
    return library
  }

  private func todo(_ text: String, in index: VaultIndex) throws -> Todo {
    try XCTUnwrap(
      index.todos(in: TodoScope()).flatMap(\.items).first { $0.task.text == text })
  }

  func testScopeSelectsNotesAndNestedFolders() throws {
    let index = try VaultIndex(seed())
    func paths(_ scope: TodoScope) -> [String] { index.todos(in: scope).map(\.path) }
    var scope = TodoScope(everything: false)
    XCTAssertEqual(paths(scope), [])
    scope.toggle("Work", folder: true)
    // "Workshop.md" only shares the prefix.
    XCTAssertEqual(Set(paths(scope)), ["Work/Plan.md", "Work/Deep/Log.md"])
    scope.toggle("Inbox.md", folder: false)
    scope.toggle("Work/Plan.md", folder: false)
    XCTAssertEqual(paths(scope).count, 3)
    scope.toggle("Work", folder: true)
    XCTAssertEqual(Set(paths(scope)), ["Inbox.md", "Work/Plan.md"])
    let all = index.todos(in: TodoScope(), excluding: ["Templates/Day.md"])
    XCTAssertEqual(
      Set(all.map(\.path)), ["Inbox.md", "Work/Plan.md", "Work/Deep/Log.md", "Workshop.md"])
    let inbox = try XCTUnwrap(all.first { $0.path == "Inbox.md" })
    XCTAssertEqual(inbox.items.map(\.task.text), ["☕ Buy beans", "Call Ana"])
    XCTAssertEqual(inbox.items.map(\.task.heading), ["Now", "Now"])
  }

  @MainActor func testToggleChangesOneCharacterInAClosedNote() throws {
    let disk = try seed()
    let library = try library(disk)
    try library.toggle(todo("☕ Buy beans", in: library.index))
    try library.toggle(todo("Call Ana", in: library.index))
    let expected = "# Now\n- [x] ☕ Buy beans\r\n- [ ] Call [[Ana]]\n"
    XCTAssertEqual(try disk.file("Inbox.md").read(), Data(expected.utf8))
    XCTAssertEqual(library.index.text["Inbox.md"], expected)
    XCTAssertEqual(library.index.matchesRebuild(try VaultIndex(disk)), [])
  }

  @MainActor func testStaleItemIsRefusedAndRelisted() throws {
    let disk = try seed()
    let library = try library(disk)
    let item = try todo("Draft", in: library.index)
    let outside = Data("New first line\n- [ ] Draft\n".utf8)
    let file = try disk.file("Work/Plan.md")
    try file.replace(outside, expecting: file.read())
    XCTAssertThrowsError(try library.toggle(item))
    XCTAssertEqual(try file.read(), outside)
    // The list now shows the note as it is on disk, so a second try works.
    try library.toggle(todo("Draft", in: library.index))
    XCTAssertEqual(try file.read(), Data("New first line\n- [x] Draft\n".utf8))
  }

  @MainActor func testToggleGoesThroughTheOpenEditor() throws {
    let disk = try seed()
    let path = "Work/Plan.md"
    let library = try library(disk, select: path)
    let session = EditorSession()
    let pipeline = DraftPipeline()
    var original = try disk.file(path).read()
    let delegate = SourceEditor.Delegate(
      Binding(
        get: { "" },
        set: { value in
          library.stageDraft(pipeline, disk: disk, path: path, original: original, text: value) {
            saved, _, _ in
            if let saved { original = saved }
          }
        }), session: session)
    session.view.delegate = delegate
    #if os(macOS)
      session.view.string = "- [ ] Draft\n  - [ ] Review\n"
    #else
      session.view.text = "- [ ] Draft\n  - [ ] Review\n"
    #endif
    library.composer = session
    session.liveSelection = NSRange(location: 8, length: 0)
    // An edit still waiting for autosave is saved along with the toggle.
    session.insert("e")
    XCTAssertTrue(library.dirty)
    XCTAssertThrowsError(try library.toggle(todo("Review", in: library.index)), "Older offsets")
    XCTAssertFalse(library.dirty)
    try library.toggle(todo("Review", in: library.index))
    let expected = "- [ ] Dreaft\n  - [x] Review\n"
    XCTAssertEqual(session.liveText, expected)
    XCTAssertEqual(session.liveSelection, NSRange(location: 9, length: 0))
    XCTAssertEqual(try disk.file(path).read(), Data(expected.utf8))
    XCTAssertFalse(library.dirty)

    // A change on disk is refused before the editor is touched, so no draft is left.
    let outside = Data("- [ ] Elsewhere\n".utf8)
    try disk.file(path).replace(outside, expecting: Data(expected.utf8))
    XCTAssertThrowsError(try library.toggle(todo("Review", in: library.index)))
    XCTAssertEqual(session.liveText, expected)
    XCTAssertFalse(library.dirty)
    XCTAssertTrue(library.index.drafts.isEmpty)
    XCTAssertEqual(try disk.file(path).read(), outside)
  }

  @MainActor func testToggleKeepsAByteOrderMark() throws {
    let disk = try temporaryVault()
    let mark = Data([0xEF, 0xBB, 0xBF])
    try disk.create("Windows.md", data: mark + Data("- [ ] Export\r\n".utf8))
    let library = try library(disk)
    try library.toggle(todo("Export", in: library.index))
    XCTAssertEqual(try disk.file("Windows.md").read(), mark + Data("- [x] Export\r\n".utf8))
  }

  @MainActor func testUnsavedDraftBlocksToggle() throws {
    let disk = try seed()
    let library = try library(disk)
    let item = try todo("Sand", in: library.index)
    let before = try disk.file("Workshop.md").read()
    library.index.drafts.append(
      VaultDisk.draft("- [ ] Sand more\n", path: "Workshop.md", original: before, session: nil))
    XCTAssertThrowsError(try library.toggle(item))
    XCTAssertEqual(try disk.file("Workshop.md").read(), before)
  }

  func testScopeIsStoredWithWorkspaceSettingsAndFollowsMoves() throws {
    let old = WorkspaceSettings.decode(
      Data(#"{"bookmarks":["A.md"],"layouts":[],"searches":["x"]}"#.utf8))
    XCTAssertEqual(old.bookmarks, ["A.md"])
    XCTAssertNil(old.todos)

    let disk = try seed()
    let key = WorkspaceSettings.key(disk.root)
    addTeardownBlock { UserDefaults.standard.removeObject(forKey: key) }
    var settings = WorkspaceSettings()
    settings.bookmarks = ["Inbox.md"]
    settings.todos = TodoScope(everything: false, folders: ["Work"], notes: ["Inbox.md"])
    UserDefaults.standard.set(try JSONEncoder().encode(settings), forKey: key)
    WorkspaceSettings.moved(["Inbox.md": "Lists/Inbox.md"], root: disk.root)
    let moved = WorkspaceSettings.decode(try XCTUnwrap(UserDefaults.standard.data(forKey: key)))
    XCTAssertEqual(moved.bookmarks, ["Lists/Inbox.md"])
    XCTAssertEqual(
      moved.todos, TodoScope(everything: false, folders: ["Work"], notes: ["Lists/Inbox.md"]))
  }

  func testSyncedRenamesApplyOncePerInstall() throws {
    let disk = try temporaryVault()
    let key = WorkspaceSettings.key(disk.root)
    addTeardownBlock { UserDefaults.standard.removeObject(forKey: key) }
    UserDefaults.standard.set(
      try JSONEncoder().encode(WorkspaceSettings(bookmarks: ["Work/A.md"])), forKey: key)
    let swap = ["Work/A.md": "Work/B.md", "Work/B.md": "Work/A.md"]
    func sync(_ id: UUID) throws -> [String] {
      WorkspaceSettings.synced(swap, template: [:], install: id, folder: "Work", root: disk.root)
      return WorkspaceSettings.decode(
        try XCTUnwrap(UserDefaults.standard.data(forKey: key))).bookmarks
    }
    let first = UUID()
    XCTAssertEqual(try sync(first), ["Work/B.md"])
    // Another folder can sync before the interrupted one is recovered.
    WorkspaceSettings.synced(
      ["Home/A.md": "Home/B.md"], template: [:], install: UUID(), folder: "Home", root: disk.root)
    XCTAssertEqual(try sync(first), ["Work/B.md"])
    XCTAssertEqual(try sync(UUID()), ["Work/A.md"])
  }

  func testDeviceMovesSkipRenamesAlreadyMadeHere() throws {
    func file(_ path: String, _ id: UUID) -> SyncRevision {
      SyncRevision(fileID: id, path: path, bytes: Data(id.uuidString.utf8))
    }
    let (a, b, c) = (UUID(), UUID(), UUID())
    let base = [file("A.md", a), file("B.md", b), file("Remote.md", c)]
    // Renamed here: B to C, then A to B. Renamed elsewhere: Remote to Far.
    let plan = try SyncPlan.make(
      base: base, remote: [base[0], base[1], file("Far.md", c)],
      local: ["B.md": base[0].bytes, "C.md": base[1].bytes, "Remote.md": base[2].bytes],
      parent: UUID(), deleteMissing: true, moved: ["A.md": "B.md", "B.md": "C.md"])
    XCTAssertEqual(plan.deviceMoves, ["Remote.md": "Far.md"])
    // Recovering a half-finished install, even twice, still knows the rename.
    let halfway = ["B.md": base[0].bytes, "C.md": base[1].bytes, "Far.md": base[2].bytes]
    XCTAssertEqual(plan.recovery(halfway).recovery(halfway).deviceMoves, ["Remote.md": "Far.md"])
  }

  #if os(macOS)
    @MainActor private func host<V: View>(_ view: V) -> NSWindow {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 520, height: 560), styleMask: [.titled],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(rootView: view)
      window.orderFront(nil)
      return window
    }

    private struct Detail: View {
      @ObservedObject var library: Library
      let root: URL
      var body: some View {
        if let path = library.selection { NotePanes(library: library, root: root, path: path) }
      }
    }

    @MainActor func testNoteOpenInAnotherWindowBlocksToggle() throws {
      let disk = try seed()
      let other = try library(disk, select: "Workshop.md")
      let library = try library(disk)
      try withExtendedLifetime(other) {
        XCTAssertThrowsError(try library.toggle(todo("Sand", in: library.index)))
        try library.toggle(todo("Ship", in: library.index))
      }
    }

    @MainActor func testOpeningATodoRevealsItsMarker() async throws {
      let disk = try seed()
      let library = try library(disk, select: "Inbox.md")
      let item = try todo("Review", in: library.index)
      let marker = try XCTUnwrap(Int(exactly: item.task.marker))
      let window = host(
        Detail(library: library, root: disk.root).environmentObject(SidebarInset()))
      defer { window.orderOut(nil) }
      for _ in 0..<500 where library.composer?.liveText.isEmpty != false {
        try await Task.sleep(for: .milliseconds(10))
      }
      // From another note, as when choosing an item in the list.
      library.navigate(item.path)
      library.markerJump = item
      for _ in 0..<500 where library.markerJump != nil {
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertNil(library.markerJump)
      XCTAssertEqual(library.composer?.liveSelection, NSRange(location: marker, length: 0))
    }
  #endif
}
