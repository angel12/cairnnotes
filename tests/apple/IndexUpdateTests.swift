import XCTest

@testable import Cairn

/// #124 and #125: sidebar search follows the index, and incremental index
/// updates for create actions equal a full rebuild.
final class IndexUpdateTests: XCTestCase {
  /// Links that change meaning when a note named "New" or a second "Same" appears.
  private func seed(_ disk: VaultDisk) throws {
    try disk.create("Index.md", data: Data("[[New]] [[Same]] [x](Deep/New.md) #home\n- [ ] task\n".utf8))
    try disk.create("Same.md", data: Data("[[Index]] [[Other/Same]]".utf8))
    try disk.create("Other/Note.md", data: Data("[[Same]] [[New#Heading]] [[Art/Curve notes.cairnink]]".utf8))
    try disk.create("Templates/Daily.md", data: Data("# {{title}}\n".utf8))
    try disk.create("Art/Curve notes.cairnink", data: exampleInk())
    try disk.create("Art/picture.png", data: Data([0x89, 0x50, 0x4E, 0x47]))
  }

  private func assertMatchesRebuild(
    _ index: VaultIndex, _ disk: VaultDisk, file: StaticString = #filePath, line: UInt = #line
  ) throws {
    let rebuilt = try VaultIndex(disk)
    XCTAssertEqual(index.matchesRebuild(rebuilt), [], file: file, line: line)
  }

  func testStructuralRefreshReusesParsingButResolvesNewDestinations() throws {
    let disk = try temporaryVault()
    try seed(disk)
    let prior = try VaultIndex(disk)
    try disk.trash("Same.md")
    try disk.create("Other/Same.md", data: Data("[[Index]]".utf8))
    try Data("#updated".utf8).write(to: disk.root.appending(path: "Templates/Daily.md"))
    let refreshed = try VaultIndex(disk, reusing: prior)
    try assertMatchesRebuild(refreshed, disk)
    XCTAssertTrue(refreshed.backlinks("Other/Same.md").contains("Index.md"))
    XCTAssertEqual(refreshed.noteTags("Templates/Daily.md"), ["updated"])
  }

  func testCreatedNotesMatchRebuild() throws {
    let disk = try temporaryVault()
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

  func testSavedLinksFollowNewNamesAndAssetPrecedence() throws {
    let disk = try temporaryVault()
    let original = Data("[[Old]] [[Old]] [[Keep]]".utf8)
    try disk.create("Ref.md", data: original)
    var index = try VaultIndex(disk)
    let edited = "[[Keep]] [[Keep#Here]] [next](New%20Name.MD#Here) ![[map.png]]"
    try disk.file("Ref.md").replace(Data(edited.utf8), expecting: original)
    index.saved(path: "Ref.md", body: edited)
    try assertMatchesRebuild(index, disk)

    for path in ["Old.md", "Keep.md", "New Name.md", "map.png.md"] {
      try disk.create(path)
      index.addNote(path, body: "")
    }
    XCTAssertEqual(index.backlinks("Old.md"), [])
    for path in ["Keep.md", "New Name.md", "map.png.md"] {
      XCTAssertEqual(index.backlinks(path), ["Ref.md"])
    }
    try assertMatchesRebuild(index, disk)

    try disk.create("map.png")
    index.addAsset("map.png")
    XCTAssertEqual(index.backlinks("map.png.md"), [])
    XCTAssertEqual(index.backlinks("map.png"), ["Ref.md"])
    try assertMatchesRebuild(index, disk)
  }

  func testCreatedFoldersMatchRebuild() throws {
    let disk = try temporaryVault()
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
    let disk = try temporaryVault()
    try disk.folder("Notes")
    XCTAssertTrue(VaultIndex.storedExactly("Notes", root: disk.root))
    try disk.createNote("Notes/Case.md", template: "", stamp: NoteStamp())
    XCTAssertTrue(VaultIndex.storedExactly("Notes/Case.md", root: disk.root))
    let alias = "notes/Case.md"
    if !FileManager.default.fileExists(atPath: disk.root.appending(path: alias).path) {
      XCTAssertThrowsError(try disk.createNote("notes/x.md", template: "", stamp: NoteStamp())) {
        XCTAssertTrue($0.localizedDescription.contains("Notes"))
      }
      XCTAssertFalse(VaultIndex.storedExactly("notes", root: disk.root))
      return
    }
    XCTAssertFalse(VaultIndex.storedExactly(alias, root: disk.root))
    try disk.createNote("notes/x.md", template: "", stamp: NoteStamp())
    guard case .rescan(let selected) = try Library.createdNote("notes/x.md", disk: disk)
    else { return XCTFail("A respelled parent needs a rescan") }
    XCTAssertEqual(selected, "Notes/x.md")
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
    let disk = try temporaryVault()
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
    let disk = try temporaryVault()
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

  func testInventoryRecognizesLocalCreationsAndRacingEdits() throws {
    let disk = try temporaryVault()
    var index = try VaultIndex(disk)
    try disk.folder("Assets")
    index.addFolder("Assets")
    try disk.create("Assets/image.png")
    index.addAsset("Assets/image.png")
    try disk.create("Deep/New.md")
    index.addNote("Deep/New.md", body: "")
    try disk.file("Deep/New.md").replace(Data("![[image.png]]".utf8), expecting: Data())
    guard case .notes(let updated, true) = try index.changes(in: disk) else {
      return XCTFail("Known creations should only require reading the new note")
    }
    try assertMatchesRebuild(updated, disk)
    guard case .unchanged = try updated.changes(in: disk) else { return XCTFail("Stale inventory") }
    try disk.create("External.md")
    guard case .rebuild = try index.changes(in: disk) else { return XCTFail("Missed external creation") }
  }

  @MainActor func testRecoveredTemplateAndRemovedTrashEntry() throws {
    let disk = try temporaryVault()
    try disk.create("Gone.md")
    try disk.trash("Gone.md")
    let library = Library()
    library.index = try VaultIndex(disk)
    let entry = try XCTUnwrap(library.index.trash.first)
    let path = "Templates/Day recovered.md"
    try disk.create(path)
    library.addRecoveredNote(path, body: "")
    XCTAssertEqual(library.templates, [path])
    try FileManager.default.removeItem(at: disk.root.appending(path: ".trash/Cairn/" + entry.id))
    guard case .notes(let updated, false) = try library.index.changes(in: disk)
    else { return XCTFail("Expected a metadata-only refresh") }
    XCTAssertTrue(updated.trash.isEmpty)
  }

  func testExistingNoteRespelledDuringLocalCreation() throws {
    let disk = try temporaryVault()
    try disk.create("Café.md")
    var index = try VaultIndex(disk)
    try disk.create("Local.md")
    index.addNote("Local.md", body: "")
    var current = try VaultIndex.inventory(disk.root)
    XCTAssertEqual(index.changedPaths(in: current), ["Local.md"])
    // Model a normalization-preserving volume even on hosts that normalize
    // names. Preserve the original stamp so only the spelling can detect it.
    let old = try XCTUnwrap(current.keys.first { $0 == "Café.md" })
    let renamed = old.utf8.elementsEqual("Café.md".utf8) ? "Cafe\u{301}.md" : "Café.md"
    let stamp = current.removeValue(forKey: old)
    current[renamed] = stamp
    XCTAssertNil(index.changedPaths(in: current))
  }

  @MainActor func testRebuildAdoptsStoredFilenameSpelling() async throws {
    let disk = try temporaryVault()
    try disk.create("Café.md")
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(disk)
    let actual = try XCTUnwrap(library.index.paths.first)
    let prior = actual.utf8.elementsEqual("Café.md".utf8) ? "Cafe\u{301}.md" : "Café.md"
    library.navigate(prior)
    library.reference = prior
    let editor = library.editorRevision
    try disk.create("External.md")
    try await library.refreshExternalChanges(disk)
    for path in [library.selection, library.tabs.first, library.reference] {
      XCTAssertTrue(try XCTUnwrap(path).utf8.elementsEqual(actual.utf8))
    }
    XCTAssertNotEqual(library.editorRevision, editor)
  }

  func testBatchedReadsKeepFailuresOrderedAndResolveAcrossBatches() throws {
    let disk = try temporaryVault()
    let broken = ["000.md", "063.md", "064.md", "127.md"]
    for n in 0..<129 {
      let path = String(format: "%03d.md", n)
      let bytes = broken.contains(path) ? Data([0xff]) : Data("[[128]]".utf8)
      try disk.create(path, data: bytes)
    }
    let index = try VaultIndex(disk)
    XCTAssertEqual(index.warnings, broken.map { "Unavailable or non-UTF-8 note · " + $0 })
    XCTAssertEqual(index.backlinks("128.md").count, 124)
    XCTAssertEqual(index.text["128.md"], "[[128]]")
  }

  func testLargeVaultSearchAndUpdates() throws {
    let disk = try temporaryVault()
    let words = "granite basalt cairn ridge saddle col tarn scree moraine summit "
    let setting = ProcessInfo.processInfo.environment["CAIRN_INDEX_BENCHMARK"]
    let count = ["1000": 1_000, "10000": 10_000, "50000": 50_000][setting ?? ""] ?? 5_000
    let hubLink = setting == nil ? "" : " [[Hub]]"
    for i in 0..<count {
      let body = "# Note \(i)\n" + String(repeating: words, count: 12)
        + "[[Note \((i + 1) % count)]]\(hubLink) #tag\(i % 50)\n"
      try autoreleasepool {
        try disk.create("Folder \(i % 40)/Note \(i).md", data: Data(body.utf8))
      }
    }
    if setting != nil {
      try autoreleasepool {
        let start = ContinuousClock.now
        let first = try VaultIndex(disk)
        print("8B count", count, "first", start.duration(to: .now))
        XCTAssertEqual(first.paths.count, count)
      }
    }
    let start = ContinuousClock.now
    var index = try VaultIndex(disk)
    if setting != nil {
      print("8B reopen", start.duration(to: .now))
      for i in 0..<5 {
        var copy = index
        let search = ContinuousClock.now
        let results = copy.search("moraine")
        let asset = ContinuousClock.now
        copy.addAsset("Folder 1/Image-\(i).png")
        let note = ContinuousClock.now
        copy.addNote("Folder 1/Added-\(i).md", body: "[[Note 1]]")
        let save = ContinuousClock.now
        for n in 0..<100 { copy.saved(path: "Folder 1/Note 1.md", body: "[[Hub]] edit \(n)") }
        let end = ContinuousClock.now
        print("8B search", search.duration(to: asset), "asset", asset.duration(to: note),
          "note", note.duration(to: save), "100 edits", save.duration(to: end))
        XCTAssertEqual(results.count, count)
        XCTAssertEqual(copy.paths.count, count + 1)
      }
      let hub = ContinuousClock.now
      index.addNote("Hub.md", body: "")
      print("8B hub", hub.duration(to: .now))
      XCTAssertEqual(index.backlinks("Hub.md").count, count)
      var usage = rusage()
      XCTAssertEqual(getrusage(RUSAGE_SELF, &usage), 0)
      print("8B peak MiB", Double(usage.ru_maxrss) / 1_048_576)
    }
    XCTAssertEqual(index.search("moraine").count, count)
    let path = "Folder 1/Created.md"
    try disk.createNote(path, template: "", stamp: NoteStamp())
    index.addNote(path, body: try XCTUnwrap(String(data: disk.file(path).read(), encoding: .utf8)))
    XCTAssertEqual(index.search("file:Created"), [path])
    index.addFolder("Folder 1/Sub")
    XCTAssertTrue(index.folders.contains("Folder 1/Sub"))
  }
}
