import XCTest

@testable import Cairn

/// #124 and #125: sidebar search follows the index, and incremental index
/// updates for create actions equal a full rebuild.
final class IndexUpdateTests: XCTestCase {
  private func vault() throws -> VaultDisk {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    return VaultDisk(root: root, recoveryRoot: root.appending(path: ".state"))
  }

  private func drawing() throws -> Data {
    let url = try XCTUnwrap(
      Bundle(for: IndexUpdateTests.self).url(forResource: "Example", withExtension: "cairnink"))
    return try Data(contentsOf: url)
  }

  /// Links that change meaning when a note named "New" or a second "Same" appears.
  private func seed(_ disk: VaultDisk) throws {
    try disk.create("Index.md", data: Data("[[New]] [[Same]] [x](Deep/New.md) #home\n- [ ] task\n".utf8))
    try disk.create("Same.md", data: Data("[[Index]] [[Other/Same]]".utf8))
    try disk.create("Other/Note.md", data: Data("[[Same]] [[New#Heading]] [[Art/Curve notes.cairnink]]".utf8))
    try disk.create("Templates/Daily.md", data: Data("# {{title}}\n".utf8))
    try disk.create("Art/Curve notes.cairnink", data: drawing())
    try disk.create("Art/picture.png", data: Data([0x89, 0x50, 0x4E, 0x47]))
  }

  private func assertMatchesRebuild(
    _ index: VaultIndex, _ disk: VaultDisk, file: StaticString = #filePath, line: UInt = #line
  ) throws {
    let rebuilt = try VaultIndex(disk)
    XCTAssertEqual(index.matchesRebuild(rebuilt), [], file: file, line: line)
    for path in rebuilt.documents {
      XCTAssertEqual(index.backlinks(path), rebuilt.backlinks(path), path, file: file, line: line)
    }
  }

  func testCreatedNotesMatchRebuild() throws {
    let disk = try vault()
    try seed(disk)
    var index = try VaultIndex(disk)
    for (path, template) in [
      ("New.md", ""), ("Deep/New.md", ""), ("Other/Same.md", "Templates/Daily.md"),
      ("Brand/new/Folder/Leaf.md", ""), ("Zebra é.md", ""), ("a.md", ""),
    ] {
      try disk.createNote(path, template: template, stamp: NoteStamp())
      let body = try XCTUnwrap(String(data: disk.file(path).read(), encoding: .utf8))
      // As `Library.createdNote`: a name the volume stored differently is rescanned.
      if VaultIndex.storedExactly(path, root: disk.root) {
        index.addNote(path, body: body)
      } else {
        XCTAssertEqual(path, "Zebra é.md", "Only a normalization change may force a rescan")
        index = try VaultIndex(disk)
      }
      try assertMatchesRebuild(index, disk)
    }
    // The new notes take over links that were dangling.
    XCTAssertTrue(index.backlinks("New.md").contains("Index.md"))
    XCTAssertEqual(index.sharedNoteNames.count, 2)
  }

  func testCreatedFoldersMatchRebuild() throws {
    let disk = try vault()
    try seed(disk)
    var index = try VaultIndex(disk)
    for path in ["Empty", "Other/Child", "One/Two/Three"] {
      try disk.folder(path)
      XCTAssertTrue(VaultIndex.storedExactly(path, root: disk.root))
      index.addFolder(path)
      try assertMatchesRebuild(index, disk)
    }
  }

  func testRespelledPathNeedsRescan() throws {
    let disk = try vault()
    try disk.folder("Notes")
    XCTAssertTrue(VaultIndex.storedExactly("Notes", root: disk.root))
    // Some volumes refuse the respelled parent outright, which is also safe.
    guard (try? disk.createNote("notes/Case.md", template: "", stamp: NoteStamp())) != nil else { return }
    // Only a case-insensitive volume can store this inside "Notes".
    if FileManager.default.fileExists(atPath: disk.root.appending(path: "Notes/Case.md").path) {
      XCTAssertFalse(VaultIndex.storedExactly("notes/Case.md", root: disk.root))
    }
    XCTAssertTrue(VaultIndex.storedExactly("Notes", root: disk.root))
  }

  @MainActor private func settle(_ library: Library) async throws {
    for _ in 0..<400 where library.busy || library.loading {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(library.busy || library.loading)
  }

  @MainActor private func searched(_ library: Library, _ done: () -> Bool) async throws {
    for _ in 0..<1_500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(done())
  }

  @MainActor func testCreateKeepsEditorAndReloadOnlyResetsChangedNote() async throws {
    let disk = try vault()
    try seed(disk)
    let library = Library()
    library.open(disk.root, select: "Index.md")
    try await settle(library)
    XCTAssertEqual(library.selection, "Index.md")
    let editor = library.editorRevision

    library.create { disk in
      try disk.folder("Projects")
      return .folder("Projects")
    }
    try await settle(library)
    XCTAssertTrue(library.index.folders.contains("Projects"))
    XCTAssertEqual(library.selection, "Index.md")
    XCTAssertEqual(library.editorRevision, editor, "Creating a folder must keep the open editor")

    library.create { disk in
      try disk.createNote("New.md", template: "", stamp: NoteStamp())
      return try Library.createdNote("New.md", disk: disk)
    }
    try await settle(library)
    XCTAssertEqual(library.selection, "New.md")
    XCTAssertEqual(library.index.backlinks("New.md"), ["Index.md", "Other/Note.md"])
    XCTAssertTrue(library.index.folders.contains("Projects"))
    try assertMatchesRebuild(library.index, VaultDisk(root: disk.root))

    // A rebuild that leaves the open note alone keeps its editor; one that
    // changes it does not.
    let kept = library.editorRevision
    try disk.create("Unrelated.md", data: Data("x".utf8))
    library.open(disk.root, select: "New.md")
    try await settle(library)
    XCTAssertEqual(library.editorRevision, kept)
    try disk.file("New.md").replace(Data("changed".utf8), expecting: Data())
    library.open(disk.root, select: "New.md")
    try await settle(library)
    XCTAssertNotEqual(library.editorRevision, kept)
  }

  @MainActor func testSearchFollowsIndexChanges() async throws {
    let disk = try vault()
    try seed(disk)
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(disk)
    library.search = "zircon"
    try await searched(library) { library.searchedQuery == "zircon" }
    XCTAssertEqual(library.searchResults, [])

    // An autosave of another note updates results without a new query.
    library.saved(path: "Same.md", body: "zircon")
    try await searched(library) { library.searchResults == ["Same.md"] }

    // So does a rebuilt index, as after a rename or a sync install. The rebuild
    // reads Same.md's unchanged file again.
    try disk.create("Found zircon.md", data: Data())
    library.index = try VaultIndex(disk)
    try await searched(library) { library.searchResults == ["Found zircon.md"] }

    library.search = ""
    XCTAssertEqual(library.searchResults, [])
    XCTAssertEqual(library.searchedQuery, "")
  }

  /// Measurements for the PR: a synthetic vault of 5,000 notes.
  func testLargeVaultTimings() throws {
    let disk = try vault()
    let words = "granite basalt cairn ridge saddle col tarn scree moraine summit "
    for i in 0..<5_000 {
      let body = "# Note \(i)\n" + String(repeating: words, count: 12) + "[[Note \((i + 1) % 5_000)]] #tag\(i % 50)\n"
      try disk.create("Folder \(i % 40)/Note \(i).md", data: Data(body.utf8))
    }
    let clock = ContinuousClock()
    var index = VaultIndex()
    let rebuild = try clock.measure { index = try VaultIndex(disk) }
    var results: [String] = []
    let search = clock.measure { results = index.search("moraine") }
    XCTAssertEqual(results.count, 5_000)
    try disk.createNote("Folder 1/Created.md", template: "", stamp: NoteStamp())
    let incremental = try clock.measure {
      index.addNote("Folder 1/Created.md", body: try XCTUnwrap(String(data: disk.file("Folder 1/Created.md").read(), encoding: .utf8)))
    }
    let folder = clock.measure { index.addFolder("Folder 1/Sub") }
    print(
      "IndexTimings · 5000 notes · rebuild \(rebuild) · search \(search) · addNote \(incremental) · addFolder \(folder)"
    )
  }
}
