import XCTest

@testable import Cairn

final class ParityTests: XCTestCase {
  private func vault() throws -> VaultDisk {
    let disk = try temporaryVault(recovery: ".test")
    try disk.create("A.md", data: Data("[[B]] [[B]] ![[Flag.png]]".utf8))
    try disk.create("B.md", data: Data("# Lake\n[[C]] #trips".utf8))
    try disk.create("C.md", data: Data("![[B#Lake]]".utf8))
    try disk.create("D.md", data: Data("OR".utf8))
    try disk.create("Flag.png")
    return disk
  }

  func testGraphAndSearch() throws {
    var index = try VaultIndex(vault())
    XCTAssertEqual(index.search("OR file:B"), ["B.md"])
    XCTAssertEqual(index.search("file:B OR"), ["B.md"])
    XCTAssertEqual(index.search("OR"), ["D.md"])
    XCTAssertEqual(index.search("\"OR\""), ["D.md"])
    XCTAssertTrue(index.search("OR OR").isEmpty)
    XCTAssertEqual(index.search("links:B"), ["A.md", "C.md"])
    XCTAssertEqual(index.search("is:orphan OR tag:trips"), ["B.md", "D.md"])
    XCTAssertEqual(index.search("linkedby:A -file:C"), ["B.md"])
    let local = index.map(query: "", focus: "A.md", depth: 1, isolates: false)
    XCTAssertEqual(local.nodes.map { index.paths[Int($0.index)] }, ["A.md", "B.md"])
    XCTAssertEqual(local.edges.count, 1)
    XCTAssertEqual(index.map(query: "", focus: "A.md", depth: 2, isolates: false).total, 3)
    XCTAssertEqual(index.map(query: "tag:trips", focus: "A.md", depth: 2, isolates: false).total, 2)
    XCTAssertEqual(index.map(query: "", focus: nil, depth: 1, isolates: true).edges.count, 2)
    index.saved(path: "A.md", body: "No links")
    XCTAssertEqual(index.map(query: "", focus: nil, depth: 1, isolates: false).total, 2)
  }

  func testReadingBlocksAndFolding() throws {
    let index = try VaultIndex(vault())
    let source = """
      ---
      title: hidden
      ---
      # First
      > [!tip]- Weather
      > Windy
      ## Child
      ![[B#Lake]]
      ```text
      # literal
      ![[A]]
      ```
      # Second
      $$x^2$$
      """
    let blocks = ReadingBlock.parse(
      source.replacingOccurrences(of: "\n", with: "\r\n"), path: "A.md", index: index)
    XCTAssertEqual(
      blocks,
      [
        .heading(1, "First"), .callout("Weather", "Windy", false), .heading(2, "Child"),
        .embed("B.md", "Lake"), .literal("# literal\n![[A]]"), .heading(1, "Second"),
        .formula("x^2"),
      ])
    XCTAssertEqual(ReadingBlock.visible(blocks, folded: [0, 2]), [0, 5, 6])
    XCTAssertEqual(ReadingBlock.visible(blocks, folded: [2]), [0, 1, 2, 5, 6])
    XCTAssertEqual(ReadingBlock.section(blocks, anchor: "child"), Array(blocks[2...4]))
    let references: [ReadingBlock] = [.prose("Before ^other"), .prose("Text ^ref"), .prose("After")]
    XCTAssertEqual(ReadingBlock.section(references, anchor: "^ref"), [.prose("Text ^ref")])
  }

  func testNativeMathAndDiagrams() {
    for text in [
      "Tickets cost $5 and $10", "$5.50 and $9.00", #"\$5 and \$10"#, "$ open $", "$x$2",
    ] {
      XCTAssertEqual(ReadingMath.inline(text), text)
    }
    XCTAssertEqual(ReadingMath.inline("Pay $5 for $x^2$ and $y_1$."), "Pay $5 for x² and y₁.")
    XCTAssertNotEqual(ReadingTarget("A.md", nil), ReadingTarget("A.md", "Lake"))
    XCTAssertEqual(ReadingTarget("A.md", "North%20Lake"), ReadingTarget("A.md", "north lake"))
    XCTAssertEqual(
      ReadingMath.display(#"\pi r^2 + \sqrt{x} + \frac{a}{b} + x_{10}"#),
      "π r² + √(x) + (a)⁄(b) + x₁₀")
    XCTAssertEqual(ReadingMath.display(#"\pilot"#), #"\pilot"#)
    XCTAssertEqual(
      FlowStep.parse("flowchart LR\nA[Start] --> B --> C[Done]"),
      [
        FlowStep(from: "Start", to: "B", vertical: false),
        FlowStep(from: "B", to: "Done", vertical: false),
      ])
    XCTAssertNil(FlowStep.parse("flowchart LR\nA --> B\nclick B callback"))
  }

  func testSavedWorkspaceSkipsMissingNotes() throws {
    let disk = try vault()
    let other = try vault()
    XCTAssertNotEqual(WorkspaceSettings.key(disk.root), WorkspaceSettings.key(other.root))
    let layout = SavedLayout(
      name: "Research", tabs: ["Old.md", "A.md"], selection: "Old.md", reference: "Gone.md",
      query: "tag:trips")
    let prefs = WorkspaceSettings(bookmarks: ["A.md"], layouts: [layout], searches: ["tag:trips"])
    let decoded = WorkspaceSettings.decode(try JSONEncoder().encode(prefs))
    XCTAssertEqual(decoded.layouts, [layout])
    let restored = layout.available(in: ["A.md"])
    XCTAssertEqual(restored.tabs, ["A.md"])
    XCTAssertEqual(restored.selection, "A.md")
    XCTAssertNil(restored.reference)
  }

  func testBoardCheckpointAndConflicts() throws {
    let disk = try vault()
    let path = try CollectionFile.canvas.create("Board", in: disk.root)
    let file = try disk.file(path)
    var first = try CanvasBuffer(disk: disk, path: path)
    var other = first
    try first.apply(.insert(id: "0000000000000001", kind: "text", content: "Local", x: 0, y: 0))
    let draft = try XCTUnwrap(first.protect(disk, path: path))
    XCTAssertThrowsError(try other.discard(disk, path: path))
    XCTAssertEqual(try VaultIndex(disk).drafts, [draft])
    var resumed = try CanvasBuffer(disk: disk, path: path)
    XCTAssertEqual(resumed.source, first.source)
    try resumed.save()
    XCTAssertTrue(try VaultIndex(disk).drafts.isEmpty)
    try resumed.discard(disk, path: path)
    try resumed.apply(.move(id: "0000000000000001", x: 8, y: 9))
    XCTAssertNotNil(try resumed.protect(disk, path: path))
    try disk.checkpoint(draft)
    let external = Data("external".utf8)
    try file.replace(external, expecting: file.read())
    for deleted in [false, true] {
      if deleted { try FileManager.default.removeItem(at: file.url) }
      XCTAssertEqual(try VaultIndex(disk).drafts, [draft])
      var conflict = try CanvasBuffer(disk: disk, path: path)
      XCTAssertThrowsError(try conflict.save())
      XCTAssertEqual(try? file.read(), deleted ? nil : external)
      try conflict.apply(.move(id: "0000000000000001", x: 1, y: 2))
      XCTAssertEqual(try conflict.protect(disk, path: path)?.base, draft.base)
      try disk.checkpoint(draft)
    }
  }

  func testCollectionCreationAndRoundTrip() throws {
    let disk = try vault()
    var sidebar = try VaultIndex(disk)
    let path = try CollectionFile.canvas.create("Plans/Trail", in: disk.root)
    XCTAssertEqual(path, "Plans/Trail.canvas")
    sidebar.addAsset(path)
    XCTAssertTrue(sidebar.folders.contains("Plans"))
    XCTAssertTrue(sidebar.tree.contains { $0.id == "Plans" })
    XCTAssertEqual(
      sidebar.target(
        try XCTUnwrap(noteLinks(source: "[[Plans/Trail.canvas]]").first), from: "A.md"), path)
    let file = try disk.file(path)
    var canvas = try CanvasBuffer(file: file)
    let original = try file.read()
    try canvas.save()
    XCTAssertEqual(try file.read(), original)
    try canvas.apply(
      .insert(id: "0000000000000001", kind: "text", content: "Trailhead", x: 0, y: 0))
    try canvas.save()
    let saved = try file.read()
    var stale = canvas
    try stale.apply(.move(id: "0000000000000001", x: 10, y: 20))
    try file.replace(original, expecting: saved)
    XCTAssertThrowsError(try stale.save())
    XCTAssertEqual(try file.read(), original)
    try file.replace(saved, expecting: original)
    XCTAssertThrowsError(try CollectionFile.canvas.create(path, in: disk.root))
    XCTAssertEqual(try disk.file(path).read(), saved)
    XCTAssertThrowsError(try CollectionFile.base.create("../escape", in: disk.root))
    let base = try CollectionFile.base.create("Notes.base", in: disk.root)
    let bytes = try disk.file(base).read()
    let definition = try baseTable(
      source: String(decoding: bytes, as: UTF8.self), inputs: VaultIndex(disk).baseInputs(),
      selected: 0)
    XCTAssertEqual(definition.titles.first, "Notes")
    XCTAssertEqual(definition.rows.count, 4)
    let mixed = "views: [{type: cards}, {type: table, order: [file.name]}]"
    XCTAssertEqual(try baseViews(source: mixed).map(\.supported), [false, true])
    let index = try VaultIndex(disk)
    let filtered = try baseTable(
      source: "filters: 'file.hasTag(\"TRIPS\")'", inputs: index.baseInputs(), selected: 0)
    XCTAssertEqual(filtered.rows.map(\.path), index.search("tag:trips"))
    XCTAssertEqual(try disk.file(base).read(), bytes)
    print("CAIRN_BOARD " + saved.base64EncodedString())
    print("CAIRN_BASE " + bytes.base64EncodedString())
  }
}
