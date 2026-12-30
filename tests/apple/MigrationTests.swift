import PDFKit
import XCTest

@testable import Cairn

final class MigrationTests: XCTestCase {
  func testReadOnlyMigrationReview() async throws {
    let disk = try temporaryVault()
    let note = """
      🌲 [[Here#Start]] [[Missing]] [[Missing]] ![[gone.png]] [[Twin]]
      [web](https://example.org) `[[code]]`
      %% [[hidden]] %%
      ```dataview
      LIST FROM "Places"
      ```
      ~~~dataviewjs
      dv.list([])
      ~~~
      > ```tasks
      > not done
      > ```
      ````markdown
      ```tracker
      ```
      ````
      ```tracker```
      ```query
      unknown:unsupported
      ```
      ```query
      tag:trail
      ```
      """
    let files = [
      "Here.md": Data(note.utf8), "Broken.md": Data([0xff, 0xfe]),
      "A/Twin.md": Data(), "B/Twin.md": Data(), ".obsidian/app.json": Data("{}".utf8),
    ]
    for (path, bytes) in files {
      let file = disk.root.appending(path: path)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try bytes.write(to: file)
    }
    func hashes() throws -> [String: String] {
      var result = [String: String]()
      for case let path as String in try XCTUnwrap(
        FileManager.default.enumerator(atPath: disk.root.path))
      {
        let url = disk.root.appending(path: path)
        if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
          result[path] = VaultDisk.digest(try Data(contentsOf: url))
        }
      }
      return result
    }
    let before = try hashes()
    let report = try await MigrationReport.inspect(VaultIndex(disk))
    XCTAssertEqual(report.skipped, ["Broken.md"])
    XCTAssertEqual(
      report.unresolved, ["Here.md → Missing", "Here.md → gone.png", "Here.md → Twin"])
    XCTAssertEqual(
      report.pluginBlocks,
      ["Dataview": ["Here.md": 2], "Tasks": ["Here.md": 1], "Unsupported query": ["Here.md": 1]])
    XCTAssertEqual(try hashes(), before)
  }
}

extension MigrationTests {
  func testSettingsPreviewAndAttachmentCapture() throws {
    let disk = try temporaryVault()
    let config = disk.root.appending(path: ".obsidian")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    let app = Data(
      #"{"attachmentFolderPath":"Media","userIgnoreFilters":["Archive/","../escape"]}"#.utf8)
    try app.write(to: config.appending(path: "app.json"))
    try Data(#"{"folder":"Journal"}"#.utf8).write(to: config.appending(path: "daily-notes.json"))
    let preview = ImportSettings.preview(disk.root)
    XCTAssertEqual(preview.exclusions, ["Archive"])
    XCTAssertEqual(preview.daily, "Journal")
    XCTAssertEqual(preview.attachment, "Media")
    XCTAssertEqual(try Data(contentsOf: config.appending(path: "app.json")), app)
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var settings = CaptureSettings.load(disk.root, defaults: defaults)
    XCTAssertEqual(settings.attachment, "./")
    settings.attachment = "../escape"
    XCTAssertThrowsError(try settings.save(disk.root, defaults: defaults))
    settings.attachment = "./Media"
    XCTAssertEqual(try settings.attachmentPath("T.png", beside: "Dir/A.md"), "Dir/Media/T.png")
    settings.attachment = "/"
    XCTAssertEqual(try settings.attachmentPath("T.png", beside: "Dir/A.md"), "T.png")
    settings.attachment = "Media"
    settings.exclusions = "Archive"
    try settings.save(disk.root, defaults: defaults)
    XCTAssertEqual(CaptureSettings.load(disk.root, defaults: defaults), settings)
    try disk.create("Dir/A.md")
    try disk.create("Archive/Test.md")
    try disk.create("Media/Guide.pdf", data: Data([0]))
    let file = CapturedFile(name: "Guide.pdf", bytes: Data([1]))
    let (path, link) = try file.install(disk, note: "Dir/A.md", settings: settings)
    XCTAssertEqual(path, "Media/Guide 2.pdf")
    XCTAssertEqual(try disk.file("Media/Guide.pdf").read(), Data([0]))
    let index = try VaultIndex(disk)
    XCTAssertEqual(
      index.target(try XCTUnwrap(noteLinks(source: link).first), from: "Dir/A.md"), path)
    XCTAssertEqual(index.searchPage("file:Test", excluding: settings.excludedPaths).paths, [])
    XCTAssertEqual(index.search("file:Test"), ["Archive/Test.md"])
    XCTAssertThrowsError(
      try CapturedFile(name: "../Other.pdf", bytes: Data([2])).install(
        disk, note: "Dir/A.md", settings: settings))
  }

  func testAttachmentScopeAndLocalNames() throws {
    let disk = try temporaryVault()
    try disk.create("Shared/Scan.pdf")
    // Some simulators deny the alternate spelling but cannot create both folders.
    do { try disk.folder("shared") } catch CocoaError.fileWriteFileExists {}
    let exact = VaultDisk.folderIdentity(disk.root.appending(path: "Shared"))
    let alternate = VaultDisk.folderIdentity(disk.root.appending(path: "shared"))
    if exact == nil || exact != alternate {
      XCTAssertThrowsError(
        try disk.checkAttachmentScope(
          note: "shared/Private.md", target: "Shared/scan.pdf", folder: "Shared"))
    }
    XCTAssertThrowsError(
      try disk.checkAttachmentScope(note: "Private.md", target: "Shared/scan.pdf", folder: "Shared")
    )
    let file = CapturedFile(name: "scan.pdf", bytes: Data([1]))
    let (_, numbered) = try file.install(disk, note: "Shared/Plan.md", settings: CaptureSettings())
    XCTAssertEqual(numbered, "![[scan 2.pdf]]")
    XCTAssertThrowsError(
      try CapturedFile(name: " Scan.pdf", bytes: Data([2])).install(
        disk, note: "Shared/Plan.md", settings: CaptureSettings()))
    try disk.create("C#/Plan.md")
    let (_, local) = try file.install(disk, note: "C#/Plan.md", settings: CaptureSettings())
    XCTAssertEqual(local, "![[scan.pdf]]")
  }

  func testSafeOpenLinksAndPages() throws {
    let disk = try temporaryVault()
    try disk.create("Dir/My Note.md")
    let index = try VaultIndex(disk)
    func parse(_ query: String) -> String? {
      URL(string: "cairnnotes://" + query).flatMap {
        OpenNoteRequest($0, root: disk.root, index: index)?.path
      }
    }
    XCTAssertEqual(parse("open?file=Dir%2FMy%20Note.md"), "Dir/My Note.md")
    for query in [
      "open?file=Missing.md", "open?file=%2e%2e%2FMy.md", "open?file=Dir/My%20Note.md&write=yes",
      "create?file=Dir/My%20Note.md", "open?file=/etc/passwd",
    ] { XCTAssertNil(parse(query)) }
    let pdf = PDFDocument()
    pdf.insert(PDFPage(), at: 0)
    pdf.insert(PDFPage(), at: 1)
    let bytes = try XCTUnwrap(pdf.dataRepresentation())
    let page = try PDFLocation(path: "Guide.pdf", fragment: "page=2")
    XCTAssertNotNil(try page.open(bytes).page(at: page.page - 1))
    XCTAssertThrowsError(try PDFLocation(path: "Guide.pdf", fragment: "page=3").open(bytes))
    XCTAssertEqual(try PDFLocation(path: "Guide.pdf", fragment: "page=2&selection=1,2").page, 2)
    XCTAssertThrowsError(try PDFLocation(path: "Guide.pdf", fragment: "page=0"))
  }

  func testCheckboxWriteReopensAndRejectsStaleData() throws {
    let disk = try temporaryVault()
    let base =
      "filters: file.ext == \"md\"\nviews:\n  - type: table\n    name: Tasks\n    order: [file.name, note.done]\n    sort: [{property: file.name, direction: DESC}]\n"
    let body = "---\r\ndone: false # keep\r\nunknown: 007\r\n---\r\nOriginal"
    try disk.create("List.base", data: Data(base.utf8))
    for path in ["A.md", "B.md"] { try disk.create(path, data: Data(body.utf8)) }
    let aliases = base.replacingOccurrences(of: "file.name", with: "file")
    XCTAssertEqual(editableBaseColumns(source: aliases), ["done"])
    XCTAssertEqual(
      editableBaseColumns(source: aliases.replacingOccurrences(of: "note.done", with: "note.file")),
      ["file"])
    let choices = editableBaseColumns(source: base)
    XCTAssertEqual(choices, ["done"])
    XCTAssertEqual(editableBaseColumns(source: base + "unsupported: true\n"), [])
    XCTAssertEqual(
      editableBaseColumns(source: base.replacingOccurrences(of: "table", with: "cards")), [])
    let change = try XCTUnwrap(
      BaseCheckbox.choices(path: "A.md", body: body, definition: base, columns: choices).first)
    let config = try disk.file("List.base")
    try config.replace(Data("changed".utf8), expecting: Data(base.utf8))
    XCTAssertThrowsError(try change.save(in: disk, base: "List.base"))
    try config.replace(Data(base.utf8), expecting: Data("changed".utf8))
    try change.save(in: disk, base: "List.base")
    XCTAssertThrowsError(try change.save(in: disk, base: "List.base"))
    let index = try VaultIndex(disk)
    XCTAssertEqual(index.text["A.md"], body.replacingOccurrences(of: "false", with: "true"))
    XCTAssertEqual(index.text["B.md"], body)
    let result = try baseTable(source: base, inputs: index.baseInputs(), selected: 0)
    XCTAssertEqual(result.rows.map(\.path), ["B.md", "A.md"])
    XCTAssertEqual(result.rows.map(\.cells), [["B", "false"], ["A", "true"]])
    XCTAssertEqual(try config.read(), Data(base.utf8))
  }
}
