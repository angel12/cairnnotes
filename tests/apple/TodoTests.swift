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

  func testItemsAreGroupedByHeadingInNoteOrder() throws {
    let disk = try temporaryVault()
    let body = "- [ ] Top\n# A\n- [ ] One\n  - [ ] Two\n# B\n- [ ] Three\n# A\n- [ ] Four\n"
    try disk.create("Plan.md", data: Data(body.utf8))
    let headings = try XCTUnwrap(VaultIndex(disk).todos(note: "Plan.md")).headings
    XCTAssertEqual(headings.map(\.title), ["", "A", "B", "A"])
    XCTAssertEqual(
      headings.map { $0.items.map(\.task.text) }, [["Top"], ["One", "Two"], ["Three"], ["Four"]])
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

  @MainActor func testDueDateIsWrittenToAClosedNote() throws {
    let disk = try seed()
    let library = try library(disk)
    try library.setDue(todo("☕ Buy beans", in: library.index), to: "2027-01-08")
    let item = try todo("☕ Buy beans", in: library.index)
    XCTAssertEqual(item.task.due, "2027-01-08")
    let expected = "# Now\n- [ ] ☕ Buy beans 📅 2027-01-08\r\n- [x] Call [[Ana]]\n"
    XCTAssertEqual(try disk.file("Inbox.md").read(), Data(expected.utf8))
    XCTAssertEqual(library.index.matchesRebuild(try VaultIndex(disk)), [])

    // Two dates are ambiguous, so the note is left for its owner to fix.
    let two = Data("- [ ] Sand 📅 2027-01-08 📅 2027-01-09\n".utf8)
    let file = try disk.file("Workshop.md")
    try file.replace(two, expecting: file.read())
    library.index = try VaultIndex(disk)
    let sand = try XCTUnwrap(library.index.todos(note: "Workshop.md")?.items.first)
    XCTAssertNil(sand.task.due)
    XCTAssertThrowsError(try library.setDue(sand, to: "2027-02-01")) {
      XCTAssertTrue($0.localizedDescription.contains("more than one due date"))
    }
    XCTAssertEqual(try file.read(), two)
  }

  func testDueDaysKeepTheirDateInEveryTimeZone() throws {
    for zone in ["Pacific/Kiritimati", "America/Sao_Paulo", "Pacific/Pago_Pago", "Asia/Beirut"] {
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
      // 2018-11-04 and 2022-03-27 have no midnight in São Paulo and Beirut.
      for text in ["2027-01-08", "2018-11-04", "2022-03-27", "2028-02-29"] {
        let day = try XCTUnwrap(DueDate.day(text, in: calendar))
        XCTAssertEqual(DueDate.text(day, in: calendar), text, zone)
      }
    }
    let now = try XCTUnwrap(DueDate.day("2026-12-31"))
    XCTAssertEqual(DueDate.label("2027-01-01", now: now), "Tomorrow")
    func matches(_ due: String?) -> [DueFilter] {
      DueFilter.allCases.filter { $0 != .any && $0.includes(due, now: now) }
    }
    XCTAssertEqual(matches("2026-12-30"), [.overdue])
    XCTAssertEqual(matches("2026-12-31"), [.today, .week])
    XCTAssertEqual(matches("2027-01-07"), [.week])
    XCTAssertEqual(matches("2027-01-08"), [])
    XCTAssertEqual(matches(nil), [.none])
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

    // A due date goes through the editor too, and the caret stays beside its text.
    try library.setDue(todo("Dreaft", in: library.index), to: "2027-01-08")
    let dated = "- [ ] Dreaft 📅 2027-01-08\n  - [x] Review\n"
    XCTAssertEqual(session.liveText, dated)
    XCTAssertEqual(try disk.file(path).read(), Data(dated.utf8))
    XCTAssertEqual(session.liveSelection, NSRange(location: 9, length: 0))
    session.liveSelection = NSRange(location: (dated as NSString).length, length: 0)
    try library.setDue(todo("Dreaft", in: library.index), to: nil)
    XCTAssertEqual(session.liveText, expected)
    XCTAssertEqual(
      session.liveSelection, NSRange(location: (expected as NSString).length, length: 0))
    XCTAssertEqual(try disk.file(path).read(), Data(expected.utf8))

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

  @MainActor private func listed(_ vault: TodoVault) async throws -> [TodoGroup] {
    for _ in 0..<1000 where vault.groups == nil && !vault.failed {
      try await Task.sleep(for: .milliseconds(10))
    }
    return try XCTUnwrap(vault.groups)
  }

  @MainActor func testAnotherVaultIsListedAndCheckedWithoutOpeningIt() async throws {
    let window = try library(try seed(), select: "Inbox.md")
    let disk = try seed()
    let key = WorkspaceSettings.key(disk.root)
    addTeardownBlock { UserDefaults.standard.removeObject(forKey: key) }
    let before = try disk.file("Workshop.md").read()
    let draft = VaultDisk.draft("- [ ] Sand more\n", path: "Workshop.md", original: before)
    // The app looks for drafts in its own support folder, not the test vault's.
    let app = VaultDisk(root: disk.root)
    addTeardownBlock { try? FileManager.default.removeItem(at: app.recovery) }
    try app.checkpoint(draft)
    let vault = TodoVault(try RecentVault.make(disk.root))
    let groups = try await listed(vault)
    XCTAssertEqual(
      Set(groups.map(\.path)), ["Inbox.md", "Work/Plan.md", "Work/Deep/Log.md", "Workshop.md"])
    // Same path as the note open in the window, but a different file.
    let item = try XCTUnwrap(groups.first { $0.path == "Inbox.md" }?.items.first)
    try vault.toggle(item, from: window)
    XCTAssertTrue(String(decoding: try disk.file("Inbox.md").read(), as: UTF8.self).contains("[x] ☕"))
    XCTAssertEqual(vault.groups?.first { $0.path == "Inbox.md" }?.items.first?.task.checked, true)
    XCTAssertTrue(try XCTUnwrap(window.index.text["Inbox.md"]).contains("[ ] ☕"))

    // Unsaved edits stay with their window, and still block a write.
    let sand = try XCTUnwrap(groups.first { $0.path == "Workshop.md" }?.items.first)
    XCTAssertThrowsError(try vault.toggle(sand, from: window))
    XCTAssertEqual(try disk.file("Workshop.md").read(), before)
    XCTAssertTrue(app.hasDraft("Workshop.md"))
    // Once that window resolves its draft, the item works without listing again.
    try app.clear("Workshop.md")
    try vault.toggle(sand, from: window)

    // A sync install holds the vault while it replaces files.
    let install = VaultReservation(try SyncIdentity.account(disk.root))
    await install.acquire()
    let ship = try XCTUnwrap(groups.first { $0.path == "Work/Deep/Log.md" }?.items.first)
    XCTAssertThrowsError(try vault.toggle(ship, from: window))
    install.release()
    try vault.toggle(ship, from: window)

    vault.setScope(TodoScope(everything: false, folders: ["Work"]))
    for _ in 0..<500 where vault.groups?.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(vault.groups?.count, 2)
    let saved = WorkspaceSettings.decode(try XCTUnwrap(UserDefaults.standard.data(forKey: key)))
    XCTAssertEqual(saved.todos?.folders, ["Work"])

    // A rename made meanwhile is shown, not undone by the next choice.
    var renamed = saved
    renamed.todos?.folders = ["Office"]
    UserDefaults.standard.set(try JSONEncoder().encode(renamed), forKey: key)
    vault.setScope(TodoScope(everything: false, folders: ["Work"], notes: ["Inbox.md"]))
    XCTAssertEqual(vault.scope.folders, ["Office"])
    let kept = WorkspaceSettings.decode(try XCTUnwrap(UserDefaults.standard.data(forKey: key)))
    XCTAssertEqual(kept.todos, renamed.todos)
  }

  @MainActor func testOverlappingVaultsGuardEachOther() async throws {
    let disk = try temporaryVault()
    // Composed on disk. URL would spell it decomposed and miss the outer draft.
    let folder = "Caf\u{e9}"
    XCTAssertEqual(mkdir(disk.root.path + "/" + folder, 0o755), 0)
    let before = Data("- [ ] Draft\n".utf8)
    let outer = VaultDisk(root: disk.root)
    let inner = VaultDisk(root: disk.root.appending(path: folder))
    try inner.create("Plan.md", data: before)
    addTeardownBlock {
      for folder in [outer.recovery, outer.state, inner.recovery] {
        try? FileManager.default.removeItem(at: folder)
      }
    }
    let window = try library(disk)
    let path = try XCTUnwrap(window.index.paths.first)
    let row = try todo("Draft", in: window.index)
    let vault = TodoVault(try RecentVault.make(inner.root))
    let groups = try await listed(vault)
    let item = try XCTUnwrap(groups.first?.items.first)

    window.navigate(path)
    XCTAssertThrowsError(try vault.toggle(item, from: window), "Open in the editor")
    window.windowClosed()
    let elsewhere = Library()

    try outer.checkpoint("- [ ] Kept\n", path: path, original: before)
    XCTAssertThrowsError(try vault.toggle(item, from: elsewhere), "Outer draft")
    try outer.clear(path)
    // An earlier version kept its journal by path until the vault is next opened.
    try FileManager.default.createDirectory(at: outer.state, withIntermediateDirectories: true)
    let journal = outer.state.appending(path: "move.json")
    try Data("{}".utf8).write(to: journal)
    XCTAssertThrowsError(try vault.toggle(item, from: elsewhere), "Outer move")
    try FileManager.default.removeItem(at: journal)
    let install = VaultReservation(try SyncIdentity.account(outer.root))
    await install.acquire()
    XCTAssertThrowsError(try vault.toggle(item, from: elsewhere), "Outer sync")
    install.release()

    // The same file listed by the outer vault respects the inner one.
    try inner.checkpoint("- [ ] Kept\n", path: "Plan.md", original: before)
    XCTAssertThrowsError(try window.toggle(row), "Inner draft")
    try inner.clear("Plan.md")
    XCTAssertEqual(try inner.file("Plan.md").read(), before)
    try vault.toggle(item, from: elsewhere)
    XCTAssertEqual(try inner.file("Plan.md").read(), Data("- [x] Draft\n".utf8))

    // Another folder now at the same path is not the vault that was listed.
    let checked = try XCTUnwrap(vault.groups?.first?.items.first)
    try FileManager.default.moveItem(at: inner.root, to: disk.root.appending(path: "Moved"))
    try FileManager.default.copyItem(at: disk.root.appending(path: "Moved"), to: inner.root)
    XCTAssertThrowsError(try vault.toggle(checked, from: elsewhere), "Replaced folder")
  }

  @MainActor func testMissingVaultIsReported() async throws {
    let disk = try seed()
    let entry = try RecentVault.make(disk.root)
    try FileManager.default.removeItem(at: disk.root)
    let vault = TodoVault(entry)
    for _ in 0..<1000 where !vault.failed { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(vault.failed)
  }

  @MainActor func testOpeningATodoSwitchesVault() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let window = try library(try seed(), select: "Inbox.md")
    let disk = try seed()
    let history = RecentVaults(defaults: defaults)
    try await history.remember(disk.root)
    let vault = TodoVault(try XCTUnwrap(history.entries.first))
    let groups = try await listed(vault)
    let item = try XCTUnwrap(groups.first { $0.path == "Work/Plan.md" }?.items.last)
    window.openFolder(
      try XCTUnwrap(vault.library?.root), history: history, replacing: vault.entry, showing: item)
    for _ in 0..<1000 where window.loading { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertFalse(window.loading)
    XCTAssertNil(window.error)
    XCTAssertEqual(window.currentPath, RecentVault.path(disk.root))
    XCTAssertEqual(window.selection, "Work/Plan.md")
    XCTAssertEqual(window.markerJump, item)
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

  @MainActor func testNoteOpenInAnotherWindowBlocksToggle() throws {
    let disk = try seed()
    let other = try library(disk, select: "Workshop.md")
    let library = try library(disk)
    try withExtendedLifetime(other) {
      XCTAssertThrowsError(try library.toggle(todo("Sand", in: library.index)))
      try library.toggle(todo("Ship", in: library.index))
    }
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

      // Setting a date from the editor is one step to undo.
      let composer = try XCTUnwrap(library.composer)
      let source = composer.liveText
      let here = try XCTUnwrap(composer.todoAtCaret(path: item.path))
      XCTAssertEqual(here.task.text, "Review")
      composer.apply(try here.dueEdit("2027-01-08"))
      XCTAssertEqual(composer.todoAtCaret(path: item.path)?.task.due, "2027-01-08")
      try XCTUnwrap(composer.view.undoManager).undo()
      XCTAssertEqual(composer.liveText, source)

      // A to-do inside a fold is dated on the first try.
      let start = (source as NSString).range(of: "\n").location
      let fold = NSRange(location: start, length: (source as NSString).length - start)
      composer.liveSelection = NSRange(location: 0, length: 0)
      composer.applyOutline([fold], jump: nil, source: source)
      XCTAssertEqual(composer.presentation.folds, [fold])
      composer.apply(try here.dueEdit("2027-01-08"))
      XCTAssertTrue(composer.liveText.contains("Review 📅 2027-01-08"))
      XCTAssertEqual(composer.liveSelection, NSRange(location: 0, length: 0))
    }
  #endif
}
