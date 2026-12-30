import XCTest

@testable import Cairn

extension XCTestCase {
  #if os(macOS)
    static var isVirtualMachine: Bool {
      var present: Int32 = 0
      var size = MemoryLayout<Int32>.size
      return sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0) == 0 && present == 1
    }
  #endif

  func bundledVault() throws -> VaultDisk {
    let source = try XCTUnwrap(Bundle.main.resourceURL).appending(path: "Vault")
    return try temporaryVault(recovery: ".test-state", copying: source)
  }

  func temporaryVault(recovery: String = ".state", copying source: URL? = nil) throws -> VaultDisk {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    if let source {
      try FileManager.default.copyItem(at: source, to: root)
    } else {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    return VaultDisk(root: root, recoveryRoot: root.appending(path: recovery))
  }

  func exampleInk() throws -> Data {
    let url = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "Example", withExtension: "cairnink"))
    return try Data(contentsOf: url)
  }
}

final class VaultTests: XCTestCase {
  @MainActor func testForegroundChangesAndUnsavedBuffer() async throws {
    let disk = try bundledVault()
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(disk)
    let path = "Welcome.md"
    library.navigate(path)
    let initial = library.editorRevision
    let other = try disk.file("North/Camp.md")
    try Data("updated [[Welcome]]".utf8).write(to: other.url, options: .atomic)
    try await library.refreshExternalChanges(disk)
    XCTAssertEqual(library.editorRevision, initial)
    XCTAssertTrue(library.index.backlinks(path).contains("North/Camp.md"))
    let file = try disk.file(path)
    try disk.create("Added.md", data: Data("new file".utf8))
    try await library.refreshExternalChanges(disk)
    XCTAssertEqual(library.index.text["Added.md"], "new file")
    XCTAssertEqual(library.selection, path)
    XCTAssertEqual(library.editorRevision, initial)
    let priorRefresh = library.syncIndexRevision
    let base = Data("external #fresh".utf8)
    try base.write(to: file.url, options: .atomic)
    try await library.refreshExternalChanges(disk)
    XCTAssertNotEqual(library.syncIndexRevision, priorRefresh)
    XCTAssertEqual(library.index.search("tag:fresh"), [path])
    library.stageDraft(DraftPipeline(), disk: disk, path: path, original: base, text: "mine") {
      _, _, _ in
    }
    try FileManager.default.removeItem(at: file.url)
    try await library.refreshExternalChanges(disk)
    XCTAssertEqual(library.draftText, "mine")
    XCTAssertTrue(library.autosave())
    XCTAssertTrue(disk.hasDraft(path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    guard case .rebuild = try library.index.changes(in: disk) else {
      return XCTFail("Missing files must invalidate the tree")
    }
  }

  @MainActor func testGroupedAutosavesAndUnavailableHistory() throws {
    let disk = try bundledVault()
    let path = "Welcome.md"
    let file = try disk.file(path)
    let first = try file.read()
    let pipeline = DraftPipeline()
    let start = ContinuousClock.now
    for i in 0..<25 {
      XCTAssertTrue(try pipeline.saveWithHistory(disk, path: path, data: Data("edit \(i)".utf8),
        expecting: file.read(), now: start.advanced(by: .seconds(i))))
    }
    let versions = try disk.versions(path)
    XCTAssertEqual(versions.count, 1)
    XCTAssertEqual(try disk.contents(XCTUnwrap(versions.first), path: path), first)
    XCTAssertTrue(try pipeline.saveWithHistory(disk, path: path, data: Data("later".utf8),
      expecting: file.read(), now: start.advanced(by: .seconds(301))))
    XCTAssertEqual(try disk.versions(path).count, 2)
    let folder = disk.recovery.appending(path: "Versions")
    try FileManager.default.removeItem(at: folder)
    try Data().write(to: folder)
    let latest = Data("still saved".utf8)
    XCTAssertFalse(try disk.saveNote(path, data: latest, expecting: file.read()))
    XCTAssertEqual(try file.read(), latest)
  }

  @MainActor func testCanvasOwnershipAndDiscardFromAnotherWindow() async throws {
    let disk = try bundledVault()
    let path = try CollectionFile.canvas.create("Shared", in: disk.root)
    let second = BoardLease()
    do {
      let first = BoardLease()
      try first.claim(disk, path: path)
      try withExtendedLifetime(first) {
        XCTAssertThrowsError(try second.claim(disk, path: path))
        var board = try CanvasBuffer(disk: disk, path: path)
        try board.apply(.insert(id: "0000000000000001", kind: "text", content: "A", x: 0, y: 0))
        _ = try board.protect(disk, path: path)
      }
    }
    try second.claim(disk, path: path)
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(disk)
    XCTAssertFalse(library.canSync(disk.root))
    var resumed = try CanvasBuffer(disk: disk, path: path)
    try resumed.discard(disk, path: path)
    try await library.refreshExternalChanges(disk)
    XCTAssertTrue(library.canSync(disk.root))
  }

  func testBoundedLocalVersionsAndGuardedRestore() throws {
    let disk = try bundledVault()
    let path = "Welcome.md"
    let file = try disk.file(path)
    for i in 1...24 {
      try disk.saveNote(path, data: Data("revision \(i)".utf8), expecting: file.read())
    }
    let latest = try file.read()
    let versions = try disk.versions(path)
    XCTAssertEqual(versions.count, 20)
    let version = try XCTUnwrap(versions.first)
    let previous = try disk.contents(version, path: path)
    XCTAssertEqual(previous, Data("revision 23".utf8))
    XCTAssertThrowsError(try disk.contents(version, path: "North/Camp.md"))
    XCTAssertThrowsError(try bundledVault().contents(version, path: path))
    try disk.checkpoint("pending", path: path, original: latest)
    XCTAssertThrowsError(try disk.restore(version, path: path, expecting: latest))
    try disk.clear(path)
    XCTAssertThrowsError(try disk.restore(version, path: path, expecting: previous))
    XCTAssertEqual(try file.read(), latest)
    try disk.restore(version, path: path, expecting: latest)
    XCTAssertEqual(try file.read(), previous)
    let undo = try XCTUnwrap(disk.versions(path).first)
    XCTAssertEqual(try disk.contents(undo, path: path), latest)
    func excluded(_ url: URL) throws -> Bool {
      let fresh = URL(fileURLWithPath: url.path)
      return try XCTUnwrap(fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup)
    }
    var expected = true
    #if os(macOS)
      // Hosted volumes can report false even for an explicitly excluded folder.
      if Self.isVirtualMachine {
        var control = disk.recovery.deletingLastPathComponent().appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: control) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try control.setResourceValues(values)
        expected = try excluded(control)
      }
    #endif
    XCTAssertEqual(try excluded(disk.recovery), expected)
    try Data("tampered".utf8).write(to: disk.recovery.appending(path: "Versions/" + undo.id))
    XCTAssertThrowsError(try disk.restore(undo, path: path, expecting: previous))
    XCTAssertEqual(try file.read(), previous)
  }
  #if os(macOS)
    @MainActor func testAgentReloadUpdatesOnlyWindowsContainingChangedNote() async throws {
      let disk = try bundledVault()
      let parent = Library()
      let nested = Library()
      let unchanged = Library()
      let outside = Library()
      let path = "North/Camp.md"
      let north = disk.root.appending(path: "North")
      parent.root = disk.root
      nested.root = north
      nested.index = try VaultIndex(VaultDisk(root: north))
      nested.navigate("Camp.md")
      unchanged.root = disk.root
      unchanged.index = try VaultIndex(disk)
      unchanged.navigate("Welcome.md")
      outside.root = disk.root.appending(path: "South")
      let otherEditor = unchanged.editorRevision
      let file = try disk.file(path)
      for text in ["approved", "undone"] {
        let editor = nested.editorRevision
        try file.replace(Data(text.utf8), expecting: file.read())
        parent.reloadAgentChange(disk.root, path: path)
        XCTAssertFalse(outside.loading)
        for window in [parent, nested, unchanged] {
          for _ in 0..<100 where window.loading { try await Task.sleep(for: .milliseconds(25)) }
          XCTAssertFalse(window.loading)
          XCTAssertNil(window.error)
        }
        XCTAssertEqual(parent.selection, path)
        XCTAssertEqual(parent.index.text[path], text)
        XCTAssertEqual(nested.index.text["Camp.md"], text)
        XCTAssertNotEqual(nested.editorRevision, editor)
        XCTAssertEqual(unchanged.index.text[path], text)
        XCTAssertEqual(unchanged.editorRevision, otherEditor)
      }
    }

    @MainActor func testAgentReviewWaitsForUnsavedEditsInOverlappingWindows() throws {
      let disk = try bundledVault()
      let editor = Library()
      editor.root = disk.root.appending(path: "North")
      editor.dirty = true
      XCTAssertFalse(editor.locked)
      XCTAssertTrue(Library.agentReviewBlocked(disk.root, target: "North/Camp.md"))
      XCTAssertFalse(Library.agentReviewBlocked(disk.root.appending(path: "South"), target: "Camp.md"))
      editor.dirty = false
      XCTAssertFalse(Library.agentReviewBlocked(disk.root, target: "North/Camp.md"))
      editor.index.drafts = [Draft(path: "Camp.md", base: "base", body: "draft")]
      XCTAssertTrue(Library.agentReviewBlocked(disk.root, target: "North/Camp.md"))
      XCTAssertFalse(Library.agentReviewBlocked(disk.root, target: "South/Camp.md"))
      editor.root = disk.root
      editor.index.drafts = [Draft(path: "North/Camp.md", base: "base", body: "draft")]
      XCTAssertTrue(Library.agentReviewBlocked(disk.root.appending(path: "North"), target: "Camp.md"))
    }
  #endif

  func testDailyNoteUsesLocalTimeAndNeverReappliesTemplate() throws {
    let disk = try bundledVault()
    let stamp = NoteStamp(Date(timeIntervalSince1970: 0), zone: TimeZone(secondsFromGMT: -3600)!)
    let template = "Templates/Work/Journal.md"
    let settings = CaptureSettings(dailyFolder: "Work/Log", dailyTemplate: template)
    let source = "---\r\ndate: {{date}}\r\n---\r\n# {{title}} 🏕 {{time}} {{unknown}}\r\n"
    try disk.create(template, data: Data(source.utf8))
    let path = try disk.dailyNote(settings, stamp: stamp)
    XCTAssertEqual(path, "Work/Log/1969-12-31.md")
    let note = try disk.file(path)
    let expected = Data(
      "---\r\ndate: 1969-12-31\r\n---\r\n# 1969-12-31 🏕 23:00 {{unknown}}\r\n".utf8)
    XCTAssertEqual(try note.read(), expected)
    try note.replace(Data("edited".utf8), expecting: expected)
    try disk.trash(template)
    XCTAssertEqual(try disk.dailyNote(settings, stamp: stamp), path)
    XCTAssertEqual(try note.read(), Data("edited".utf8))
    XCTAssertEqual(stamp.render("{{title}}", for: "A/{{time}}.md"), "{{time}}")
  }

  func testCaptureCreationFailsSafely() throws {
    let disk = try bundledVault()
    let stamp = NoteStamp()
    let template = "Templates/Bad.md"
    let settings = CaptureSettings(dailyFolder: "", dailyTemplate: template)
    let path = stamp.day + ".md"
    XCTAssertThrowsError(try disk.dailyNote(settings, stamp: stamp))
    try disk.create(template, data: Data([0xff]))
    XCTAssertThrowsError(try disk.dailyNote(settings, stamp: stamp))
    XCTAssertFalse(FileManager.default.fileExists(atPath: disk.root.appending(path: path).path))
    XCTAssertEqual(try disk.dailyNote(CaptureSettings(dailyFolder: ""), stamp: stamp), path)
    XCTAssertThrowsError(try disk.createNote(path, template: "", stamp: stamp))
    XCTAssertEqual(try disk.file(path).read(), Data(("# " + stamp.day + "\n\n").utf8))
  }

  func testCapturePreferencesAreVaultScoped() throws {
    let root = try bundledVault().root
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = CaptureSettings(
      dailyFolder: "", templateFolder: "Forms", dailyTemplate: "Forms/A.md")
    try settings.save(root, defaults: defaults)
    XCTAssertThrowsError(
      try CaptureSettings(dailyFolder: "../Outside").save(root, defaults: defaults))
    XCTAssertThrowsError(
      try CaptureSettings(templateFolder: ".hidden").save(root, defaults: defaults))
    XCTAssertEqual(CaptureSettings.load(root, defaults: defaults), settings)
    XCTAssertEqual(CaptureSettings.load(try bundledVault().root, defaults: defaults), CaptureSettings())
    XCTAssertEqual(
      settings.templates(in: ["Forms/A.md", "Forms/B/C.md", "Forms2/D.md"]),
      ["Forms/A.md", "Forms/B/C.md"])
  }

  func testEnumerationThroughLinkedParentKeepsPathsRelative() throws {
    let disk = try bundledVault()
    try disk.create("North/Maps/2026/Trail.md")
    try disk.create("North/Maps/2026/Flag.png")
    try FileManager.default.createSymbolicLink(
      at: disk.root.appending(path: "North/Shortcut"),
      withDestinationURL: disk.root.appending(path: "South"))
    // Expand the link by two components independently of any /var alias.
    let destination = disk.root.appending(path: "Storage/Vaults/Active")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    try FileManager.default.moveItem(
      at: disk.root.appending(path: "North"), to: destination.appending(path: "North"))
    let parent = disk.root.appending(path: "Linked")
    try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: destination)
    let index = try VaultIndex(VaultDisk(root: parent.appending(path: "North")))
    XCTAssertEqual(index.paths, ["Camp.md", "Maps/2026/Trail.md"])
    XCTAssertEqual(index.folders.sorted(), ["Maps", "Maps/2026"])
    XCTAssertEqual(index.assets, ["Maps/2026/Flag.png"])
  }

  func testSharedNamesAloneProduceNoWarnings() throws {
    let disk = try bundledVault()
    try disk.create("Journal/A/Café.md")
    try disk.create("Journal/B/CAFE\u{301}.md")
    let index = try VaultIndex(VaultDisk(root: disk.root.appending(path: "Journal")))
    XCTAssertEqual(index.sharedNoteNames, [["A/Café.md", "B/CAFE\u{301}.md"]])
    XCTAssertEqual(index.warnings, [])
  }

  func testSharedNoteNamesAreGroupedSeparatelyFromWarnings() throws {
    let disk = try bundledVault()
    try disk.create("Template/Day.md")
    try disk.create("Journal/Day.md")
    try disk.create("Archive/Day.md")
    try disk.create("Unreadable.md", data: Data([0xff]))
    let index = try VaultIndex(disk)
    XCTAssertEqual(index.sharedNoteNames, [
      ["North/Camp.md", "South/Camp.md"],
      ["Archive/Day.md", "Journal/Day.md", "Template/Day.md"],
    ])
    XCTAssertFalse(index.warnings.contains { $0.contains("Day.md") || $0.contains("Camp.md") })
    XCTAssertTrue(index.warnings.contains { $0.contains("Unreadable.md") })
    XCTAssertEqual(index.backlinks("North/Camp.md"), ["Welcome.md"])
  }

  func testQuickSwitcherDisambiguatesAliasesAndRefreshesOnSave() {
    var index = VaultIndex()
    index.addNote("North/Base.md", body: "---\naliases: [Camping, Camp]\n---\n")
    index.addNote("South/Base.md", body: "---\naliases:\n  - Camp\n---\n")
    index.addNote("Camp.md", body: "[[Camp#Map]]")
    index.addNote("Camping.md", body: "")
    let results = index.quickResults(" camp ")
    XCTAssertEqual(
      results.map(\.path), ["Camp.md", "North/Base.md", "South/Base.md", "Camping.md"])
    XCTAssertEqual(results.map(\.alias), [nil, "Camp", "Camp", nil])
    XCTAssertEqual(index.quickMatches("south CAMP"), ["South/Base.md"])
    index.saved(path: "South/Base.md", body: "---\nalias: Lake\n---\n")
    XCTAssertTrue(index.quickMatches("south camp").isEmpty)
    XCTAssertEqual(index.quickMatches("lake"), ["South/Base.md"])
    index.saved(path: "South/Base.md", body: "aliases: Lake")
    XCTAssertTrue(index.quickMatches("lake").isEmpty)
  }

  func testQuickSwitcherRanksNamesBeforeFolders() throws {
    var index = try VaultIndex(bundledVault())
    XCTAssertEqual(index.quickMatches("  CAMP "), ["North/Camp.md", "South/Camp.md"])
    XCTAssertEqual(index.quickMatches("camp north"), ["North/Camp.md"])
    XCTAssertTrue(index.quickMatches("sunrise").isEmpty)
    index.paths = ["Camp/Trip.md", "My camp.md", "Camping.md", "Camp.md"]
    XCTAssertEqual(index.quickMatches("Camp"), Array(index.paths.reversed()))
    XCTAssertEqual(index.quickMatches(""), index.paths)
  }

  @MainActor func testOpenTodayAutosavesLatestEdit() throws {
    let library = Library()
    let disk = try bundledVault()
    library.root = disk.root
    let path = NoteStamp().path(in: "daily")
    library.index.paths = [path, "Welcome.md"]
    library.navigate("Welcome.md")
    let original = try disk.file("Welcome.md").read()
    let pipeline = DraftPipeline()
    for text in ["first", "latest"] {
      library.stageDraft(pipeline, disk: disk, path: "Welcome.md", original: original, text: text) {
        _, _, _ in
      }
    }
    library.openToday()
    XCTAssertEqual(library.selection, path)
    XCTAssertFalse(library.dirty)
    XCTAssertNil(library.draftText)
    XCTAssertEqual(try disk.file("Welcome.md").read(), Data("latest".utf8))
    XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
    XCTAssertEqual(library.index.text["Welcome.md"], "latest")
  }

  @MainActor func testAutosaveAfterTypingPause() async throws {
    let disk = try bundledVault()
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(disk)
    library.navigate("Welcome.md")
    let file = try disk.file("Welcome.md")
    var base = try file.read()
    let pipeline = DraftPipeline()
    var saved = [Data]()
    for text in ["first", "latest [[Pack list]]"] {
      library.stageDraft(pipeline, disk: disk, path: "Welcome.md", original: base, text: text) {
        data, _, _ in
        if let data {
          base = data
          saved.append(data)
        }
      }
    }
    XCTAssertEqual(try file.read(), base)
    for _ in 0..<100 where library.dirty { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertEqual(saved, [Data("latest [[Pack list]]".utf8)])
    XCTAssertEqual(try file.read(), base)
    XCTAssertEqual(library.index.links["Welcome.md"]?.first?.target, "Pack list")
    XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
    library.stageDraft(pipeline, disk: disk, path: "Welcome.md", original: base, text: "again") {
      _, _, _ in
    }
    XCTAssertTrue(library.autosave())
    XCTAssertFalse(library.dirty)
    XCTAssertEqual(try file.read(), Data("again".utf8))
    XCTAssertFalse(library.canSync(disk.root))
    XCTAssertTrue(library.canSync(disk.root, now: .now.advanced(by: .seconds(6))))
  }

  @MainActor func testAutosaveProtectsExternalChanges() throws {
    let disk = try bundledVault()
    let library = Library()
    library.root = disk.root
    library.navigate("Welcome.md")
    let file = try disk.file("Welcome.md")
    let base = try file.read()
    library.stageDraft(
      DraftPipeline(), disk: disk, path: "Welcome.md", original: base, text: "local"
    ) { _, _, _ in }
    try file.replace(Data("external".utf8), expecting: base)
    XCTAssertTrue(library.autosave())
    XCTAssertTrue(library.dirty)
    XCTAssertEqual(try file.read(), Data("external".utf8))
    var warnings = [String]()
    XCTAssertEqual(disk.drafts(warnings: &warnings).first?.body, "local")
    XCTAssertTrue(library.error?.contains("separate copy") == true)
    library.error = nil
    library.navigate("Other.md")
    XCTAssertNil(library.error)
    XCTAssertEqual(library.index.drafts.first?.body, "local")
  }

  @MainActor func testUndoAfterConflictKeepsTheVisibleBufferRecoverable() throws {
    let disk = try bundledVault()
    let library = Library()
    library.root = disk.root
    let path = "Welcome.md"
    library.navigate(path)
    let file = try disk.file(path)
    let base = try file.read()
    let pipeline = DraftPipeline()
    try file.replace(Data("external".utf8), expecting: base)
    for text in ["local", String(decoding: base, as: UTF8.self)] {
      library.stageDraft(pipeline, disk: disk, path: path, original: base, text: text) {
        saved, _, _ in XCTAssertNil(saved)
      }
      XCTAssertTrue(library.autosave())
      XCTAssertTrue(library.dirty)
      XCTAssertEqual(library.index.drafts.first?.body, text)
    }
    library.navigate("Other.md")
    let index = try VaultIndex(disk)
    let copy = try XCTUnwrap(index.restored.first)
    XCTAssertNotEqual(copy, path)
    XCTAssertEqual(try disk.file(copy).read(), base)
    XCTAssertEqual(try file.read(), Data("external".utf8))
  }

  @MainActor func testFailedDraftWriteKeepsEditorOpen() throws {
    let disk = try bundledVault()
    let library = Library()
    library.root = disk.root
    library.navigate("Welcome.md")
    let file = try disk.file("Welcome.md")
    let broken = VaultDisk(root: disk.root, recoveryRoot: file.url)
    library.stageDraft(
      DraftPipeline(), disk: broken, path: "Welcome.md", original: try file.read(), text: "keep"
    ) { _, _, _ in }
    try file.replace(Data("external".utf8), expecting: file.read())
    library.navigate("Other.md")
    XCTAssertEqual(library.selection, "Welcome.md")
    XCTAssertTrue(library.dirty)
    XCTAssertEqual(library.draftText, "keep")
    XCTAssertNotNil(library.error)
    library.closeTab("Welcome.md")
    XCTAssertEqual(library.tabs, ["Welcome.md"])
  }

  func testPropertyRoundTrip() throws {
    let header =
      "---\r\n# keep\r\ntags: [field/trips] # keep this comment\r\ncount: 2\r\ndone: false\r\nday: 2026-01-01\r\n---\r\n"
    var model = try Properties(header + "🏔️ body\r\n")
    XCTAssertEqual(model.length, header.utf16.count)
    XCTAssertEqual(try model.rendered(), header)
    XCTAssertEqual(model.fields.map(\.kind), [.tags, .number, .checkbox, .date])
    model.fields[1].value = "42"
    XCTAssertEqual(
      try model.rendered(), header.replacingOccurrences(of: "count: 2", with: "count: 42"))
    model.fields[0].value = "field/trips, walks"
    model.fields.remove(at: 2)
    model.fields.append(.init(key: "name", value: "A: \"B\""))
    let edited = try model.rendered()
    XCTAssertTrue(edited.contains("] # keep this comment\r\n"))
    let parsed = try Properties(edited)
    XCTAssertEqual(
      parsed.fields.map(\.value), ["field/trips, walks", "42", "2026-01-01", "A: \"B\""])
    var fresh = try Properties("# Title\r\nBody")
    fresh.fields.append(.init(key: "done", kind: .checkbox, value: "true"))
    XCTAssertEqual(try fresh.rendered(), "---\r\ndone: true\r\n---\r\n")
  }

  func testPropertyRenamesPreserveYAMLTypesAndComments() throws {
    let source =
      "---\nstatus: null\nlabels: [true, 1]\nproject: hello\t# audit\ntitle: \"A # B\"  # keep\n---\n"
    var model = try Properties(source)
    XCTAssertEqual(model.fields[3].value, "A # B")
    model.fields[0].key = "state"
    model.fields[1].key = "values"
    model.fields[2].value = "next"
    model.fields[3].value = "C # D"
    let result = try model.rendered()
    XCTAssertEqual(
      result,
      "---\nstate: null\nvalues: [true, 1]\nproject: \"next\"\t# audit\ntitle: \"C # D\"  # keep\n---\n"
    )
    XCTAssertEqual(try Properties(result).rendered(), result)
  }

  func testListEditsPreserveSurvivingItems() throws {
    let nested = "---\nitems:\n  - - inner\n  - outer\n---\n"
    XCTAssertThrowsError(try Properties(nested))
    XCTAssertThrowsError(
      try Properties.insertion(
        template: nested, source: "", selection: .init(location: 0, length: 0)))
    var form = try Properties(
      "---\nyears:\n  - 2023\n  - 2024  # current\ntags: [\"🌲\", \"camp\"]\n---\n")
    form.fields[0].value = "2024"
    form.fields[1].value = "🌲, peak"
    let updated = try form.rendered()
    XCTAssertEqual(updated, "---\nyears:\n  - 2024  # current\ntags: [\"🌲\",\"peak\"]\n---\n")
    XCTAssertEqual(try Properties(updated).fields[1].kind, .tags)
    form.fields[0].value = "2023"
    XCTAssertThrowsError(try form.rendered())
  }

  func testUnsafePropertyEdits() throws {
    for source in [
      "---\nmissing: end\n", "---\nnested:\n  inner: 2\n---\n", "---\na: one\nA: two\n---",
      "---\nbody: |\n  hello\n---\n",
    ] {
      XCTAssertThrowsError(try Properties(source))
    }
    var model = try Properties("---\ncount: 1\n---")
    model.fields[0].value = "1\nnew: key"
    XCTAssertThrowsError(try model.rendered())
    model.fields[0].value = "12"
    model.fields.append(.init(key: "COUNT"))
    XCTAssertThrowsError(try model.rendered())
  }

  func testQuotedFrontmatterTagsAndComments() {
    var index = VaultIndex()
    index.paths = ["A.md", "B.md"]
    index.saved(path: "A.md", body: "---\r\ntags: [\"#work/field\", 'gear'] # ignored\r\n---\r\n")
    index.saved(path: "B.md", body: "---\ntags:\n  - lake\n  # keep\n  - '#work'\n---\n")
    XCTAssertEqual(index.search("tag:work"), index.paths)
    XCTAssertEqual(index.search("tag:gear"), ["A.md"])
    XCTAssertEqual(index.search("tag:lake"), ["B.md"])
    XCTAssertEqual(index.search("tag:ignored"), [])
  }

  func testSearchTagVariantsAndNumericExclusion() {
    var index = VaultIndex()
    index.paths = ["A.md", "B.md"]
    index.saved(path: "A.md", body: "---\nTags: work docs c#\n---\n#123 #123abc")
    index.saved(path: "B.md", body: "---\ntag: [work, 123]\n---\n")
    XCTAssertEqual(index.search("tag:work"), index.paths)
    XCTAssertEqual(index.search("tag:docs tag:c# tag:123abc"), ["A.md"])
    XCTAssertTrue(index.search("tag:123").isEmpty)
  }

  func testPropertyURLAndDay() throws {
    var model = try Properties("---\nsource: https://example.org\nwhen: 2024-02-29\n---\n")
    model.fields[0].value = "https://example.org/a/b"
    XCTAssertTrue(try model.rendered().contains("\"https://example.org/a/b\""))
    XCTAssertEqual(model.fields[1].kind, .date)
    model.fields[1].value = "2025-02-29"
    XCTAssertThrowsError(try model.rendered())
  }

  @MainActor func testNavigationShortcutGuards() throws {
    let library = Library()
    library.root = try bundledVault().root
    var calls = 0
    library.noteSheetOpen = true
    library.navigationShortcut { calls += 1 }
    XCTAssertEqual(calls, 0)
    XCTAssertNil(library.error)
    library.noteSheetOpen = false
    library.dirty = true
    library.navigationShortcut { calls += 1 }
    XCTAssertNil(library.error)
    XCTAssertEqual(calls, 1)
    library.busy = true
    library.navigationShortcut { calls += 1 }
    XCTAssertEqual(calls, 1)
  }

  func testCompoundSearch() throws {
    let disk = try bundledVault()
    try disk.create(
      "Work/Lake report.md",
      data: Data(
        "---\ntags:\n  - Field/camp\n---\n# Lake\n- [ ] Pack tent #gear\n- [x] Return\n".utf8))
    let index = try VaultIndex(disk)
    let report = ["Work/Lake report.md"]
    XCTAssertEqual(index.search("tag:field -path:work"), ["Welcome.md"])
    XCTAssertEqual(index.search("tag:#FIELD path:work task:open"), report)
    XCTAssertEqual(index.search("tag:gear task:done file:\"lake report\""), report)
    XCTAssertEqual(index.search("content:\"Pack tent\" -file:welcome"), report)
    XCTAssertEqual(index.search("lake -content:tent"), ["Welcome.md"])
    XCTAssertTrue(index.search("tag:ge").isEmpty)
    var changed = index
    changed.saved(path: "Work/Lake report.md", body: "Code only ` #gear `")
    XCTAssertTrue(changed.search("tag:gear").isEmpty)
    XCTAssertTrue(changed.search("path:Work task:open").isEmpty)
    XCTAssertTrue(index.search("task:open -task:done path:work").isEmpty)
  }

  @MainActor func testTabAndPaneNavigation() {
    let library = Library()
    library.navigate("A.md")
    library.navigate("B.md")
    library.reference = "C.md"
    library.busy = true
    library.swapPanes()
    library.closeTab("A.md")
    library.cycleTab(1)
    XCTAssertEqual(library.selection, "B.md")
    XCTAssertEqual(library.tabs, ["A.md", "B.md"])
    library.busy = false
    library.dirty = true
    library.swapPanes()
    XCTAssertEqual(library.selection, "C.md")
    XCTAssertEqual(library.reference, "B.md")
    library.cycleTab(1)
    XCTAssertEqual(library.selection, "A.md")
    library.closeTab("A.md")
    XCTAssertEqual(library.selection, "B.md")
    for i in 1...10 { library.navigate("\(i).md") }
    XCTAssertEqual(library.tabs.count, 8)
    XCTAssertEqual(library.tabs.first, "3.md")
  }

  func testSyntheticDailyWorkflow() throws {
    let disk = try bundledVault()
    let template = "Templates/Journal.md"
    let text =
      "---\ntags: [cairn/trial]\nday: {{date}}\ndone: false\n---\n# {{title}}\n\n- [ ] ==Review== [[Welcome]]\n"
    try disk.create(template, data: Data(text.utf8))
    for i in 0..<7 {
      let stamp = NoteStamp(
        Date(timeIntervalSince1970: TimeInterval(1_767_225_600 + i * 86400)),
        zone: TimeZone(secondsFromGMT: 0)!)
      let settings = CaptureSettings(dailyTemplate: template)
      let path = try disk.dailyNote(settings, stamp: stamp)
      let note = try disk.file(path)
      let before = try note.read()
      let source = String(decoding: before, as: UTF8.self)
      var model = try Properties(source)
      model.fields[2].value = "true"
      let result =
        try model.rendered()
        + (source as NSString).substring(from: model.length).replacingOccurrences(
          of: "[ ]", with: "[x]")
      let bytes = Data(result.utf8)
      try note.replace(bytes, expecting: before)
      XCTAssertEqual(try disk.dailyNote(settings, stamp: stamp), path)
      XCTAssertEqual(try note.read(), bytes)
      #if os(macOS)
        print("CAIRN_DAILY " + stamp.day + " " + bytes.base64EncodedString())
      #endif
    }
    let index = try VaultIndex(disk)
    XCTAssertEqual(index.search("path:Daily/ tag:cairn task:done").count, 7)
    XCTAssertEqual(index.backlinks("Welcome.md").filter { $0.hasPrefix("Daily/") }.count, 7)
  }

  func testLocalWorkflows() throws {
    let disk = try bundledVault()
    let index = try VaultIndex(disk)
    XCTAssertEqual(index.tree.first { $0.id == "North" }?.children?.first?.id, "North/Camp.md")
    XCTAssertEqual(index.search("SUNRISE"), ["Welcome.md"])
    XCTAssertEqual(index.backlinks("Welcome.md"), ["North/Camp.md"])
    XCTAssertEqual(index.backlinks("North/Camp.md"), ["Welcome.md"])
    try disk.folder("Ideas")
    let original = "Ideas/Topic.md"
    let text = "[[Welcome]]\r\n[items](../Pack%20list.md)\r\n"
    try disk.create(original, data: Data(text.utf8))
    XCTAssertThrowsError(try disk.create(original))
    try disk.create(
      "Reader.md",
      data: Data("🗺 [[Ideas/Topic#Section|a]] [b](Ideas/Topic.md) `[[Ideas/Topic]]`".utf8))
    let next = "Projects/Deep/New topic.md"
    let plan = try VaultIndex(disk).plan(from: original, to: next)
    try disk.move(plan)
    let after = try VaultIndex(disk)
    XCTAssertEqual(after.text[next], "[[Welcome]]\r\n[items](../../Pack%20list.md)\r\n")
    XCTAssertEqual(
      after.text["Reader.md"],
      "🗺 [[New topic#Section|a]] [b](Projects/Deep/New%20topic.md) `[[Ideas/Topic]]`")
    XCTAssertEqual(after.backlinks(next), ["Reader.md"])
    try disk.trash(next)
    let trashed = try XCTUnwrap(disk.trashed().first)
    XCTAssertEqual(trashed.path, next)
    let trash = disk.root.appending(path: ".trash/Cairn")
    let container = trash.appending(path: String(trashed.id.split(separator: "/")[0]))
    try disk.restore(trashed)
    XCTAssertFalse(FileManager.default.fileExists(atPath: container.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: trash.path))
    XCTAssertEqual(try VaultIndex(disk).text[next], after.text[next])
    XCTAssertTrue(try disk.trashed().isEmpty)
  }

  func testSafety() throws {
    let disk = try bundledVault()
    let plan = try VaultIndex(disk).plan(from: "Welcome.md", to: "Elsewhere.md")
    try Data("external".utf8).write(to: disk.root.appending(path: "North/Camp.md"))
    XCTAssertThrowsError(try disk.move(plan))
    XCTAssertThrowsError(try disk.create("../outside.md"))
    XCTAssertThrowsError(try disk.create(".obsidian/danger.md"))
    try FileManager.default.createSymbolicLink(
      at: disk.root.appending(path: "alias"),
      withDestinationURL: disk.root.deletingLastPathComponent())
    XCTAssertThrowsError(try disk.create("alias/outside.md"))
    try disk.trash("Welcome.md")
    let entry = try XCTUnwrap(disk.trashed().first)
    try disk.create("Welcome.md", data: Data("replacement".utf8))
    XCTAssertThrowsError(try disk.restore(entry))
    XCTAssertEqual(try disk.file("Welcome.md").read(), Data("replacement".utf8))
  }

  @MainActor func testCompositionEndingWithoutAnotherEditRetriesAutosave() async throws {
    let disk = try bundledVault()
    let library = Library()
    let path = "Welcome.md"
    let file = try disk.file(path)
    let before = Data("first line\nsecond line".utf8)
    let after = Data("peer line\nsecond line".utf8)
    try file.replace(before, expecting: file.read())
    library.root = disk.root
    library.incomingNote = (path, before, after)
    var composing = true
    var saved: Data?
    library.stageDraft(
      DraftPipeline(), disk: disk, path: path, original: before, text: "first line\nlocal line",
      canRebase: { !composing }
    ) { data, _, _ in saved = data }
    try file.replace(after, expecting: before)
    XCTAssertFalse(library.autosave())
    composing = false
    for _ in 0..<50 where library.dirty { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertEqual(saved, Data("peer line\nlocal line".utf8))
    XCTAssertFalse(library.dirty)
  }

  @MainActor func testOpenDraftAfterSyncIndexFindsMissingOriginal() async throws {
    let disk = try bundledVault()
    // The workspace opens the standard vault recovery directory.
    let vault = VaultDisk(root: disk.root)
    let path = "Welcome.md"
    let file = try vault.file(path)
    try vault.checkpoint("unfinished note", path: path, original: file.read())
    try FileManager.default.removeItem(at: file.url)
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(vault, recoverDrafts: false)
    XCTAssertNil(library.index.text[path])
    library.openDraft(path)
    for _ in 0..<100 where library.selection == nil { try await Task.sleep(for: .milliseconds(25)) }
    let recovered = try XCTUnwrap(library.selection)
    XCTAssertNotEqual(recovered, path)
    XCTAssertEqual(library.index.text[recovered], "unfinished note")
    XCTAssertTrue(library.index.drafts.isEmpty)
  }

  func testSyncIndexOnlyListsDraftsWithOutstandingEdits() throws {
    let disk = try bundledVault()
    let file = try disk.file("Welcome.md")
    let before = try file.read()
    try disk.checkpoint("saved edit", path: "Welcome.md", original: before)
    XCTAssertEqual(try VaultIndex(disk, recoverDrafts: false).drafts.map(\.path), ["Welcome.md"])
    try file.replace(Data("saved edit".utf8), expecting: before)
    XCTAssertTrue(try VaultIndex(disk, recoverDrafts: false).drafts.isEmpty)
    var warnings: [String] = []
    XCTAssertEqual(disk.drafts(warnings: &warnings).map(\.path), ["Welcome.md"])
  }

  func testImageAndDraftConflict() throws {
    let disk = try bundledVault()
    let bytes = try disk.file("Flag.png").read()
    let path = "North/Camp.md"
    let (_, embed) = try CapturedFile(name: "Image-test.png", bytes: bytes)
      .install(disk, note: path, settings: CaptureSettings())
    let index = try VaultIndex(disk)
    let link = try XCTUnwrap(noteLinks(source: embed).first)
    let target = try XCTUnwrap(index.target(link, from: path))
    XCTAssertTrue(target.hasPrefix("North/Image-"))
    XCTAssertEqual(try disk.file(target).read(), bytes)
    let file = try disk.file(path)
    let before = try file.read()
    try disk.checkpoint("draft", path: path, original: before)
    var warnings: [String] = []
    let draft = try XCTUnwrap(disk.drafts(warnings: &warnings).first)
    XCTAssertEqual(try disk.recover(draft), path)
    try file.replace(Data("external".utf8), expecting: before)
    let recovered = try disk.recover(draft)
    XCTAssertNotEqual(recovered, path)
    XCTAssertEqual(try disk.file(recovered).read(), Data("draft".utf8))
    XCTAssertEqual(try file.read(), Data("external".utf8))
    XCTAssertTrue(disk.drafts(warnings: &warnings).isEmpty)
    XCTAssertTrue(warnings.isEmpty)
  }

  func testInterruptedMoveAndDamagedDraft() throws {
    let disk = try bundledVault()
    try disk.create("Other.md", data: Data("[[Welcome]]".utf8))
    let plan = try VaultIndex(disk).plan(from: "Welcome.md", to: "New.md")
    try disk.checkpoint("unsaved", path: "Pack list.md", original: disk.file("Pack list.md").read())
    let damaged = disk.recovery.appending(path: "bad.draft")
    try Data([255]).write(to: damaged)
    let journal = disk.recovery.appending(path: "move.json")
    try JSONEncoder().encode(plan).write(to: journal)
    try FileManager.default.moveItem(at: disk.file(plan.from).url, to: disk.file(plan.to).url)
    try Data("external".utf8).write(to: disk.file("North/Camp.md").url)
    for _ in 0..<2 {
      let index = try VaultIndex(disk)
      XCTAssertEqual(index.text["Other.md"], "[[New]]")
      XCTAssertEqual(index.text["North/Camp.md"], "external")
      XCTAssertEqual(index.drafts.first?.body, "unsaved")
      XCTAssertTrue(
        index.warnings.contains { $0.contains("North/Camp.md") && $0.contains(".unresolved") })
      XCTAssertTrue(index.warnings.contains { $0.contains("bad.draft") })
      XCTAssertEqual(try Data(contentsOf: damaged), Data([255]))
      XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }
    try disk.move(VaultIndex(disk).plan(from: "Other.md", to: "Next.md"))
  }

  func testUnreadableSubfolder() throws {
    let disk = try bundledVault()
    let path = disk.root.appending(path: "North").path
    let fm = FileManager.default
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
    let index = try VaultIndex(disk)
    XCTAssertNotNil(index.text["Welcome.md"])
    XCTAssertTrue(index.warnings.contains { $0.contains("North") })
  }

  func testShortestUniqueSuffixWhenMoveShadowsLink() throws {
    let disk = try bundledVault()
    try disk.create("A/Old/Log.md")
    try disk.create("B/Other.md")
    try disk.create("B/Ref.md", data: Data("[[Log#Today]] [[Other|alias]] [[welcome]]".utf8))
    try disk.move(VaultIndex(disk).plan(from: "B/Other.md", to: "B/Log.md"))
    let index = try VaultIndex(disk)
    XCTAssertEqual(index.text["B/Ref.md"], "[[Old/Log#Today]] [[B/Log|alias]] [[welcome]]")
    XCTAssertEqual(index.backlinks("A/Old/Log.md"), ["B/Ref.md"])
    XCTAssertEqual(index.backlinks("B/Log.md"), ["B/Ref.md"])
  }

  func testRenameRewritesNestedEscapedAndTableLinks() throws {
    let disk = try bundledVault()
    try disk.create("img.png", data: Data([1]))
    try disk.create("Q&A.md")
    try disk.create("Note.md")
    try disk.create(
      "Ref.md",
      data: Data(
        ("山 [![x](img.png)](img.png) [![y](Note.md)](Note.md) [faq](Q\\&A.md#Q\\&A)\n\n"
          + "| a |\n|---|\n| [[Note\\|Alias]] |\n").utf8))
    try disk.move(VaultIndex(disk).plan(from: "Note.md", to: "Topic.md"))
    try disk.move(VaultIndex(disk).plan(from: "Q&A.md", to: "Q&A 2.md"))
    XCTAssertEqual(
      try VaultIndex(disk).text["Ref.md"],
      "山 [![x](img.png)](img.png) [![y](Topic.md)](Topic.md) [faq](Q%26A%202.md#Q\\&A)\n\n"
        + "| a |\n|---|\n| [[Topic\\|Alias]] |\n")
    try disk.move(VaultIndex(disk).plan(from: "Ref.md", to: "Archive/Ref.md"))
    let index = try VaultIndex(disk)
    XCTAssertEqual(
      index.text["Archive/Ref.md"],
      "山 [![x](../img.png)](../img.png) [![y](../Topic.md)](../Topic.md) "
        + "[faq](../Q%26A%202.md#Q\\&A)\n\n| a |\n|---|\n| [[Topic\\|Alias]] |\n")
    XCTAssertEqual(index.backlinks("Q&A 2.md"), ["Archive/Ref.md"])
    XCTAssertEqual(index.backlinks("Topic.md"), ["Archive/Ref.md"])
  }

  func testBacklinkEditsAndAttachmentMoves() throws {
    let disk = try bundledVault()
    let pdf = Data([1, 2])
    try disk.create("docs/spec v1.pdf", data: pdf)
    try disk.create(
      "Ref.md", data: Data("[[cre\u{302}te]] [[CRÊTE]] [PDF](docs/spec%20v1.pdf#page=2)".utf8))
    var index = try VaultIndex(disk)
    XCTAssertEqual(index.backlinks("Crête.md"), ["Ref.md"])
    let plan = try index.plan(from: "Ref.md", to: "Archive/Ref.md")
    index.saved(path: "Ref.md", body: "[[welcome]]")
    XCTAssertEqual(index.backlinks("Crête.md"), [])
    XCTAssertEqual(index.backlinks("Welcome.md"), ["North/Camp.md", "Ref.md"])
    try disk.move(plan)
    let moved = try VaultIndex(disk)
    XCTAssertEqual(
      moved.text[plan.to], "[[cre\u{302}te]] [[CRÊTE]] [PDF](../docs/spec%20v1.pdf#page=2)")
    XCTAssertEqual(moved.backlinks("docs/spec v1.pdf"), [plan.to])
    XCTAssertEqual(try disk.file("docs/spec v1.pdf").read(), pdf)
  }

  @MainActor func testDraftDebounceAndFlush() async throws {
    let disk = try bundledVault()
    let path = "Welcome.md"
    let before = try disk.file(path).read()
    let queue = DraftPipeline()
    var completions = 0
    for text in ["old", "[[Camp]]"] {
      queue.schedule(disk: disk, path: path, original: before, text: text) {
        completions += 1
      }
    }
    var warnings: [String] = []
    XCTAssertTrue(disk.drafts(warnings: &warnings).isEmpty)
    for _ in 0..<100 where completions == 0 { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertEqual(completions, 1)
    XCTAssertEqual(disk.drafts(warnings: &warnings).first?.body, "[[Camp]]")
    queue.schedule(disk: disk, path: path, original: before, text: "new") { XCTFail() }
    try queue.flush()
    XCTAssertEqual(disk.drafts(warnings: &warnings).first?.body, "new")
    queue.schedule(disk: disk, path: path, original: before, text: "cancel") { XCTFail() }
    try queue.clear(disk: disk, path: path)
    try await Task.sleep(for: .milliseconds(450))
    XCTAssertTrue(disk.drafts(warnings: &warnings).isEmpty)
  }

  @MainActor func testLiveReloadPreservesEditorOnlyForUnchangedText() async throws {
    let disk = try bundledVault()
    let library = Library()
    library.root = disk.root
    library.index = try VaultIndex(disk)
    library.navigate("Welcome.md")
    let editor = library.editorRevision
    for path in ["Pack list.md", "Welcome.md"] {
      let file = try disk.file(path)
      try file.replace(Data("from another device".utf8), expecting: file.read())
      library.open(disk.root, select: "Welcome.md", liveSync: true)
      for _ in 0..<100 where library.loading { try await Task.sleep(for: .milliseconds(25)) }
      XCTAssertFalse(library.loading)
      XCTAssertNil(library.error)
      XCTAssertEqual(library.index.text[path], "from another device")
      XCTAssertEqual(library.editorRevision == editor, path != "Welcome.md")
    }
  }

  @MainActor func testMutationOffMainActor() async throws {
    let library = Library()
    library.root = try bundledVault().root
    library.perform { disk in
      XCTAssertFalse(Thread.isMainThread)
      _ = try disk.file("Welcome.md").read()
      throw VaultIssue("probe")
    }
    XCTAssertTrue(library.locked)
    for _ in 0..<100 where library.busy { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertFalse(library.locked)
    XCTAssertEqual(library.error, "probe")
  }

  func testSampleRetryAfterPartialWrite() throws {
    let disk = try bundledVault()
    let file = try disk.file("Welcome.md")
    let state = disk.root.appending(path: ".state")
    let seed = try XCTUnwrap(Bundle.main.resourceURL).appending(path: "Welcome.yrs")
    let store = SampleStore(file: file, state: state)
    let original = try file.read()
    let local = original + Data("local".utf8)
    try file.replace(local, expecting: original)
    let sent = try store.prepare(original: local, seed: seed)
    let retry = try store.prepare(original: local, seed: seed)
    XCTAssertEqual(try merge(state: sent.bytes, remote: retry.bytes).body, sent.body)
    let remote = try edit(state: sent.bytes, body: sent.body + " remote", name: "Welcome.md")
    try store.stage(remote, expecting: local)
    let fm = FileManager.default
    try fm.removeItem(at: state)
    try fm.createDirectory(at: state, withIntermediateDirectories: false)
    XCTAssertThrowsError(try store.resume())
    XCTAssertTrue(store.pending)
    XCTAssertEqual(try file.read(), Data(remote.body.utf8))
    try fm.removeItem(at: state)
    let reopened = SampleStore(file: file, state: state)
    try reopened.resume()
    XCTAssertNil(try reopened.resume())
    XCTAssertEqual(try Data(contentsOf: state), remote.bytes)
    try reopened.stage(remote, expecting: file.read())
    try file.replace(original, expecting: Data(remote.body.utf8))
    XCTAssertThrowsError(try reopened.resume())
    XCTAssertEqual(try file.read(), original)
    XCTAssertTrue(reopened.pending)
  }
}
