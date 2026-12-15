import SwiftUI
import XCTest

@testable import Cairn

/// Drafts, recovery and autosave edge cases: several windows on one vault,
/// folder identity, failed loads and input-method composition.
final class DraftSafetyTests: XCTestCase {
  private func fixture() throws -> VaultDisk {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let source = try XCTUnwrap(Bundle.main.resourceURL).appending(path: "Vault")
    try FileManager.default.copyItem(at: source, to: dir)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return VaultDisk(root: dir, recoveryRoot: dir.appending(path: ".test-state"))
  }

  /// A vault whose recovery folder lives outside it, so the vault can be renamed.
  private func detachedFixture() throws -> (vault: URL, recovery: URL) {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let source = try XCTUnwrap(Bundle.main.resourceURL).appending(path: "Vault")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: dir.appending(path: "Vault"))
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return (dir.appending(path: "Vault"), dir.appending(path: "Recovery"))
  }

  // MARK: #76

  @MainActor func testOneWindowsSaveKeepsAnotherWindowsDraft() throws {
    let disk = try fixture()
    let path = "Welcome.md"
    let file = try disk.file(path)
    let base = try file.read()
    let first = Library()
    let second = Library()
    for library in [first, second] {
      library.root = disk.root
      library.index = try VaultIndex(disk)
      library.navigate(path)
    }
    let one = DraftPipeline()
    let two = DraftPipeline()
    first.stageDraft(one, disk: disk, path: path, original: base, text: "first") { _, _, _ in }
    XCTAssertTrue(first.autosave())
    // The second window still edits the old text, so its save conflicts and keeps a draft.
    second.stageDraft(two, disk: disk, path: path, original: base, text: "second") { _, _, _ in }
    XCTAssertTrue(second.autosave())
    XCTAssertTrue(second.dirty)
    // The first window keeps typing: it checkpoints and saves again.
    first.stageDraft(one, disk: disk, path: path, original: Data("first".utf8), text: "again") {
      _, _, _ in
    }
    try one.flush()
    XCTAssertTrue(first.autosave())
    XCTAssertEqual(try file.read(), Data("again".utf8))
    var warnings = [String]()
    XCTAssertEqual(disk.drafts(warnings: &warnings).map(\.body), ["second"])
    XCTAssertTrue(second.dirty)
    // Next launch surfaces the kept draft as a separate copy, since the note moved on.
    let index = try VaultIndex(disk)
    let copy = try XCTUnwrap(index.restored.first)
    XCTAssertNotEqual(copy, path)
    XCTAssertEqual(try disk.file(copy).read(), Data("second".utf8))
    XCTAssertTrue(disk.drafts(warnings: &warnings).isEmpty)
  }

  func testEverySessionsDraftOfOneNoteIsRecovered() throws {
    let disk = try fixture()
    let path = "Welcome.md"
    let base = try disk.file(path).read()
    // Two windows' checkpoints and one from a version before sessions, all over the same text.
    try disk.checkpoint("one", path: path, original: base, session: UUID().uuidString)
    try disk.checkpoint("two", path: path, original: base, session: UUID().uuidString)
    try disk.checkpoint("legacy", path: path, original: base)
    var warnings = [String]()
    XCTAssertEqual(Set(disk.drafts(warnings: &warnings).map(\.body)), ["one", "two", "legacy"])
    XCTAssertTrue(disk.hasDraft(path))
    let index = try VaultIndex(disk)
    // One reopens in place; the others become separate copies. Nothing is dropped.
    XCTAssertEqual(index.drafts.map(\.path), [path])
    let copies = index.restored.filter { $0 != path }
    XCTAssertEqual(copies.count, 2)
    var bodies = Set(try copies.map { String(decoding: try disk.file($0).read(), as: UTF8.self) })
    bodies.insert(try XCTUnwrap(index.drafts.first).body)
    XCTAssertEqual(bodies, ["one", "two", "legacy"])
    XCTAssertEqual(try disk.file(path).read(), base)
  }

  @MainActor func testReopenedDraftIsOwnedByTheNewEditor() throws {
    let disk = try fixture()
    let path = "Welcome.md"
    let base = try disk.file(path).read()
    let earlier = UUID().uuidString
    try disk.checkpoint("kept", path: path, original: base, session: earlier)
    let draft = try XCTUnwrap(VaultIndex(disk).drafts.first)
    let pipeline = DraftPipeline()
    try pipeline.adopt(draft, disk: disk)
    var warnings = [String]()
    XCTAssertEqual(disk.drafts(warnings: &warnings).map(\.session), [pipeline.session])
    try pipeline.clear(disk: disk, path: path)
    XCTAssertFalse(disk.hasDraft(path))
  }

  // MARK: #119

  func testDraftsFollowTheFolderNotItsPath() throws {
    let (vault, recovery) = try detachedFixture()
    let path = "Welcome.md"
    let disk = VaultDisk(root: vault, recoveryRoot: recovery)
    XCTAssertNotEqual(disk.recovery, disk.state)
    try disk.checkpoint("kept", path: path, original: disk.file(path).read(), session: UUID().uuidString)
    let renamed = vault.deletingLastPathComponent().appending(path: "Renamed")
    try FileManager.default.moveItem(at: vault, to: renamed)
    var warnings = [String]()
    let moved = VaultDisk(root: renamed, recoveryRoot: recovery)
    XCTAssertEqual(moved.drafts(warnings: &warnings).map(\.body), ["kept"])
    // A different folder now at the old path never sees the draft.
    try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: false)
    try Data("other".utf8).write(to: vault.appending(path: path))
    let stranger = VaultDisk(root: vault, recoveryRoot: recovery)
    XCTAssertTrue(stranger.drafts(warnings: &warnings).isEmpty)
    let index = try VaultIndex(stranger)
    XCTAssertTrue(index.restored.isEmpty)
    XCTAssertEqual(try stranger.file(path).read(), Data("other".utf8))
    XCTAssertEqual(moved.drafts(warnings: &warnings).map(\.body), ["kept"])
  }

  func testDraftsAndMoveRecordsFromThePathKeyedFolderAreAdopted() throws {
    let (vault, recovery) = try detachedFixture()
    let path = "Welcome.md"
    let disk = VaultDisk(root: vault, recoveryRoot: recovery)
    let base = try disk.file(path).read()
    // What the previous version wrote: drafts and move records under a digest of the path.
    try FileManager.default.createDirectory(at: disk.state, withIntermediateDirectories: true)
    let legacy = disk.state.appending(path: VaultDisk.digest(Data(path.utf8)) + ".draft")
    try JSONEncoder().encode(Draft(path: path, base: VaultDisk.digest(base), body: "older"))
      .write(to: legacy)
    let unresolved = disk.state.appending(path: UUID().uuidString + ".unresolved")
    try Data("{}".utf8).write(to: unresolved)
    try Data("Links not updated".utf8).write(to: unresolved.appendingPathExtension("txt"))
    let agents = disk.state.appending(path: "Agents")
    try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)

    let index = try VaultIndex(disk)
    XCTAssertEqual(index.drafts.map(\.body), ["older"])
    XCTAssertTrue(index.warnings.contains { $0.contains("Links not updated") })
    XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: unresolved.path))
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: disk.recovery.appending(path: legacy.lastPathComponent).path))
    // Other per-vault state stays keyed by path.
    XCTAssertTrue(FileManager.default.fileExists(atPath: agents.path))
    XCTAssertTrue(disk.hasDraft(path))
  }

  // MARK: #123

  @MainActor func testFailedDraftRecoveryLoadsNothing() throws {
    let disk = try fixture()
    let path = "Welcome.md"
    let file = try disk.file(path)
    let base = try file.read()
    let draft = VaultDisk.draft("kept", path: path, original: base)
    XCTAssertEqual(
      try NoteView.load(file, disk: disk, draft: draft),
      .note(original: base, body: "kept", draft: draft))
    // The note changed elsewhere, so recovery needs a separate copy, which cannot be written.
    try file.replace(Data("external".utf8), expecting: base)
    let fm = FileManager.default
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: disk.root.path)
    XCTAssertThrowsError(try NoteView.load(file, disk: disk, draft: draft))
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: disk.root.path)
    XCTAssertEqual(try file.read(), Data("external".utf8))
    guard case .recovered(let copy) = try NoteView.load(file, disk: disk, draft: draft) else {
      return XCTFail("Expected a recovered copy")
    }
    XCTAssertEqual(try disk.file(copy).read(), Data("kept".utf8))
    XCTAssertEqual(try file.read(), Data("external".utf8))
  }

  // MARK: #73

  @MainActor func testLongTypingBurstIsCheckpointed() async throws {
    let disk = try fixture()
    let path = "Welcome.md"
    let before = try disk.file(path).read()
    // A long debounce stands in for typing that never pauses, however slow the test machine.
    let pipeline = DraftPipeline(debounce: .seconds(30), checkpointInterval: .milliseconds(200))
    var completions = 0
    var typed = ""
    var warnings = [String]()
    let start = ContinuousClock.now
    while ContinuousClock.now - start < .milliseconds(150) {
      typed += "a"
      pipeline.schedule(disk: disk, path: path, original: before, text: typed) { completions += 1 }
      try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(disk.drafts(warnings: &warnings).isEmpty)
    // The first keystroke after the interval checkpoints the burst so far.
    typed += "b"
    pipeline.schedule(disk: disk, path: path, original: before, text: typed) { completions += 1 }
    for _ in 0..<200 where disk.drafts(warnings: &warnings).isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(completions, 0)
    XCTAssertEqual(disk.drafts(warnings: &warnings).first?.body, typed)
    XCTAssertEqual(try disk.file(path).read(), before)
    try pipeline.clear(disk: disk, path: path)
    try await Task.sleep(for: .milliseconds(450))
    XCTAssertTrue(disk.drafts(warnings: &warnings).isEmpty)
  }

  // MARK: #126

  @MainActor func testNewDrawingIsMarkedOnlyWhenCreated() async throws {
    let disk = try fixture()
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(disk)
    let path = "Sketch.cairnink"
    try disk.createInk(path)
    library.perform(editNewDrawing: true) { disk in
      try disk.createInk(path)
      return path
    }
    for _ in 0..<200 where library.busy { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertNotNil(library.error)
    XCTAssertNil(library.newDrawing)
    library.error = nil
    let fresh = "Fresh.cairnink"
    library.perform(editNewDrawing: true) { disk in
      try disk.createInk(fresh)
      return fresh
    }
    for _ in 0..<200 where library.busy || library.loading {
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTAssertNil(library.error)
    XCTAssertEqual(library.newDrawing, fresh)
  }

  #if os(macOS)
    // MARK: #73

    @MainActor func testQuittingSavesEveryWindowsPendingEdit() throws {
      let disk = try fixture()
      let file = try disk.file("Welcome.md")
      let other = try disk.file("Pack list.md")
      let edits = [(Library(), file, "first window"), (Library(), other, "second window")]
      for (library, note, text) in edits {
        library.root = disk.root
        let path = try XCTUnwrap(note.url.path.components(separatedBy: "/").last)
        library.navigate(path)
        // Typed inside the debounce: nothing written yet.
        library.stageDraft(DraftPipeline(), disk: disk, path: path, original: try note.read(), text: text) {
          _, _, _ in
        }
        XCTAssertTrue(library.dirty)
      }
      Library.autosaveAllWindows()
      for (library, note, text) in edits {
        XCTAssertFalse(library.dirty)
        XCTAssertEqual(try note.read(), Data(text.utf8))
      }
    }

    // MARK: #127

    @MainActor func testClosingAWindowWithAKeptDraftReleasesIt() throws {
      let disk = try fixture()
      let path = "Welcome.md"
      let file = try disk.file(path)
      let base = try file.read()
      weak var released: Library?
      func keepDraftAndClose() throws {
        let library = Library()
        released = library
        library.root = disk.root
        library.navigate(path)
        // Like the editor's completion, this refers back to the library.
        library.stageDraft(DraftPipeline(), disk: disk, path: path, original: base, text: "local") {
          _, _, _ in _ = library.root
        }
        try file.replace(Data("external".utf8), expecting: base)
        XCTAssertTrue(library.autosave())
        XCTAssertTrue(library.dirty)
        XCTAssertTrue(Library.agentReviewBlocked(disk.root, target: "Other.md"))
        library.windowClosed()
      }
      // `NSHashTable.allObjects` hands back autoreleased arrays that briefly hold the library.
      try autoreleasepool { try keepDraftAndClose() }
      XCTAssertNil(released)
      XCTAssertFalse(Library.agentReviewBlocked(disk.root, target: "Other.md"))
      var warnings = [String]()
      XCTAssertEqual(disk.drafts(warnings: &warnings).map(\.body), ["local"])
    }

    // MARK: #128

    @MainActor func testComposingTextIsStagedOnlyOnceCommitted() throws {
      let session = EditorSession()
      var text = "Hi "
      var changes = 0
      let delegate = SourceEditor.Delegate(
        Binding(get: { text }, set: { text = $0 }), session: session)
      session.view.delegate = delegate
      session.view.string = text
      // As in the app: a TextKit 2 view in a scroll view, first responder in a key window.
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let scroll = NSScrollView()
      scroll.documentView = session.view
      window.contentView = scroll
      window.makeKeyAndOrderFront(nil)
      defer { window.orderOut(nil) }
      XCTAssertTrue(window.makeFirstResponder(session.view))
      XCTAssertNotNil(session.view.textLayoutManager)
      session.view.setSelectedRange(NSRange(location: 3, length: 0))
      let observer = NotificationCenter.default.addObserver(
        forName: NSText.didChangeNotification, object: session.view, queue: nil
      ) { _ in changes += 1 }
      defer { NotificationCenter.default.removeObserver(observer) }
      session.view.setMarkedText(
        "に", selectedRange: NSRange(location: 1, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0))
      RunLoop.current.run(until: Date().addingTimeInterval(0.2))
      XCTAssertTrue(session.liveComposing)
      XCTAssertEqual(session.view.string, "Hi に")
      // Whether or not AppKit reports marked text as a change, the editor must not stage it.
      print("IME observation (macOS): text-change notifications while composing: \(changes)")
      XCTAssertEqual(text, "Hi ")
      session.view.insertText("日", replacementRange: NSRange(location: NSNotFound, length: 0))
      XCTAssertFalse(session.liveComposing)
      XCTAssertEqual(text, "Hi 日")
      // A composition left open when the note is left is committed and staged.
      session.view.setMarkedText(
        "ほ", selectedRange: NSRange(location: 1, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0))
      XCTAssertEqual(text, "Hi 日")
      session.commitComposition()
      XCTAssertFalse(session.liveComposing)
      XCTAssertEqual(text, "Hi 日ほ")
    }

    @MainActor func testLeavingANoteCommitsAnOpenComposition() throws {
      let disk = try fixture()
      let path = "Welcome.md"
      let file = try disk.file(path)
      let base = try file.read()
      let library = Library()
      library.root = disk.root
      library.index = try VaultIndex(disk)
      library.navigate(path)
      let session = EditorSession()
      let pipeline = DraftPipeline()
      let delegate = SourceEditor.Delegate(
        Binding(
          get: { "" },
          set: { value in
            library.stageDraft(pipeline, disk: disk, path: path, original: base, text: value) {
              _, _, _ in
            }
          }), session: session)
      session.view.delegate = delegate
      session.view.string = "Hi "
      session.view.setSelectedRange(NSRange(location: 3, length: 0))
      library.composer = session
      session.view.setMarkedText(
        "に", selectedRange: NSRange(location: 1, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0))
      XCTAssertFalse(library.dirty)
      library.navigate("Other.md")
      XCTAssertFalse(library.dirty)
      XCTAssertEqual(try file.read(), Data("Hi に".utf8))
    }
  #else
    // MARK: #128

    @MainActor func testComposingTextIsStagedOnlyOnceCommitted() throws {
      let session = EditorSession()
      var text = "Hi "
      var changes = 0
      let delegate = SourceEditor.Delegate(
        Binding(get: { text }, set: { text = $0 }), session: session)
      session.view.delegate = delegate
      session.view.text = text
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
      session.view.frame = window.bounds
      window.addSubview(session.view)
      window.makeKeyAndVisible()
      defer { window.isHidden = true }
      XCTAssertTrue(session.view.becomeFirstResponder())
      session.view.selectedRange = NSRange(location: 3, length: 0)
      let observer = NotificationCenter.default.addObserver(
        forName: UITextView.textDidChangeNotification, object: session.view, queue: nil
      ) { _ in changes += 1 }
      defer { NotificationCenter.default.removeObserver(observer) }
      session.view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
      RunLoop.current.run(until: Date().addingTimeInterval(0.2))
      XCTAssertTrue(session.liveComposing)
      XCTAssertEqual(session.view.text, "Hi に")
      print("IME observation (iOS): text-change notifications while composing: \(changes)")
      XCTAssertEqual(text, "Hi ")
      session.commitComposition()
      XCTAssertFalse(session.liveComposing)
      XCTAssertEqual(text, "Hi に")
    }
  #endif
}
