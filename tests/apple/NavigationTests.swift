import XCTest

@testable import Cairn

final class NavigationTests: XCTestCase {
  func testSearchPathsAndContext() throws {
    var index = VaultIndex()
    index.addNote("Camp.md", body: "---\nregion: west\n---\n- [ ] Pack tent\nLake shore")
    index.addNote("Trail.md", body: "---\nregion: east\n---\n- [x] Pack stove\nForest")
    index.addNote("Map.md", body: "Lake shore\n```\n- [ ] Pack lunch\n```")
    XCTAssertEqual(
      index.searchPage("task:Pack").contexts,
      ["Camp.md": "- [ ] Pack tent", "Trail.md": "- [x] Pack stove"])
    XCTAssertEqual(index.search("task-todo:Pack"), ["Camp.md"])
    XCTAssertEqual(index.search("task-done:Pack"), ["Trail.md"])
    XCTAssertEqual(index.search("[region]"), ["Camp.md", "Trail.md"])
    XCTAssertEqual(index.searchPage("[region:west]").contexts, ["Camp.md": "region: west"])
    let query = "(Lake OR Forest) -file:Map"
    XCTAssertEqual(
      index.searchPage(query).contexts, ["Camp.md": "Lake shore", "Trail.md": "Forest"])
    XCTAssertEqual(index.search("-(Lake OR Forest)"), [])
    XCTAssertEqual(
      ReadingBlock.parse("```query\n" + query + "\n```", path: "Map.md", index: index),
      [.query(query)])
    XCTAssertTrue(index.search("task:x").isEmpty)
    XCTAssertNil(index.searchPage("/").issue)
    index.addNote("Field/Archive/Lake.md", body: "/Lake")
    index.addNote("Trips/Forest.md", body: "")
    XCTAssertEqual(
      index.searchPage("path:/Archive OR path:Trips/").paths,
      ["Field/Archive/Lake.md", "Trips/Forest.md"])
    XCTAssertEqual(index.searchPage(#""/Lake" path:Archive/"#).paths, ["Field/Archive/Lake.md"])
    for invalid in [
      "Lake OR", "/ Lake/ OR Forest", "[region:/west/]", "(unclosed", "[region", "unknown:term",
      "/regex/", "/Lake OR Forest/", "/Lake path:Archive/ OR Forest", "is:missing",
    ] {
      XCTAssertNotNil(index.searchPage(invalid).issue, invalid)
    }
  }

  func testQuickCreateChecksNamesDespiteInformationalWarnings() throws {
    let disk = try bundledVault()
    try disk.create("spec.pdf")
    try disk.quickCreate("Trip.md")
    XCTAssertEqual(try disk.file("Trip.md").read(), Data())
    try disk.create("Next.md", data: Data("---\naliases: [Voyage]\n---\n".utf8))
    XCTAssertThrowsError(try disk.quickCreate("Voyage.md"))
    try disk.create("Broken.md", data: Data([0xff]))
    XCTAssertThrowsError(try disk.quickCreate("Another.md"))
  }

  func testAliasLinksAndMentions() throws {
    var index = VaultIndex()
    index.addNote("North/Base.md", body: "---\naliases: [Camp]\n---\n# Map")
    index.addNote("South/Base.md", body: "")
    index.addNote(
      "Ref.md", body: "---\nx: Camp\n---\n[[North/Base|Camp]] \n`Camp` %%Camp%% Camping")
    index.addNote("Other.md", body: "Meet at Camp.")
    XCTAssertEqual(index.mentions(of: "North/Base.md"), ["Other.md": "Meet at Camp."])
    XCTAssertNil(index.quickCreation("base"))
    XCTAssertNil(index.quickCreation("CAMP"))
    XCTAssertNil(index.quickCreation("../Trip"))
    XCTAssertEqual(index.quickCreation("Trip"), "Trip.md")
    let source = "🌲 [[Camp#Map]]"
    let request = LinkRequest(
      source: source, selection: NSRange(location: source.utf16.count - 2, length: 0))
    XCTAssertEqual(request.query, "Camp#Map")
    let result = try XCTUnwrap(index.quickResults("Camp").first)
    let markup = try XCTUnwrap(
      request.replacement(result, fragment: "Map", index: index, from: "Ref.md"))
    let code = LinkRequest(source: "`[[Camp`", selection: NSRange(location: 7, length: 0))
    XCTAssertNil(code.replacement(result, fragment: nil, index: index, from: "Ref.md"))
    XCTAssertEqual(
      (source as NSString).replacingCharacters(in: request.range, with: markup),
      "🌲 [[/North/Base.md#Map|Camp]]")
    let link = try XCTUnwrap(noteLinks(source: markup).first)
    XCTAssertEqual(index.target(link, from: "Ref.md"), "North/Base.md")
    XCTAssertEqual(link.fragment, "Map")
    for fragment in ["Map", "^camp"] {
      let ambiguous = try XCTUnwrap(noteLinks(source: "[[Base#\(fragment)]]").first)
      XCTAssertNil(index.target(ambiguous, from: "Ref.md"))
      XCTAssertEqual(
        LinkRequest(source: "", selection: NSRange(), target: ambiguous.target).fragment, fragment)
    }
    index.addNote("Trip (2024).md", body: "")
    let trip = try XCTUnwrap(index.quickResults("Trip").first)
    XCTAssertEqual(
      index.wikiMarkup(trip, from: "Ref.md", fragment: nil), "[[/Trip (2024).md|Trip (2024)]]")
    index.addNote("Trip%20Plan.md", body: "")
    let percent = try XCTUnwrap(index.quickResults("Trip%20Plan").first)
    XCTAssertEqual(
      index.wikiMarkup(percent, from: "Ref.md", fragment: "Map"),
      "[Trip%20Plan](</Trip%2520Plan.md#Map>)")
  }

  func testMovePreviewSeparatesManualReferencesWithoutWriting() throws {
    let disk = try temporaryVault()
    let ref =
      "---\nrelated: \"[[Base]]\"\n---\n[[Base#^camp]]\n\n[home\npage]: Base.md\n> [quote]: Base.md\n[more]:\n  Base.md\n"
    try disk.create("Ref.md", data: Data(ref.utf8))
    try disk.create("Base.md", data: Data("Here ^camp".utf8))
    let board =
      #"{"nodes":[{"id":"1","type":"file","file":"Base.md","x":0,"y":0,"width":20,"height":40}],"edges":[]}"#
    try disk.create("Escaped.md", data: Data(#"[trip]: Trip\(2024\).md"#.utf8))
    try disk.create("Trip.canvas", data: Data(board.utf8))
    let index = try VaultIndex(disk)
    let plan = try index.plan(from: "Base.md", to: "New.md")
    let warnings = index.manualReferences(from: plan.from)
    XCTAssertEqual(warnings.filter { $0.contains("reference definition") }.count, 3)
    XCTAssertTrue(
      index.manualReferences(from: "Trip(2024).md").contains { $0.contains("Escaped.md") })
    for label in ["property link", "Canvas file card"] {
      XCTAssertTrue(warnings.contains { $0.contains(label) }, "\(warnings)")
    }
    let changed = try XCTUnwrap(plan.changes.first)
    XCTAssertEqual(
      String(decoding: changed.after, as: UTF8.self),
      ref.replacingOccurrences(of: "[[Base#^camp]]", with: "[[New#^camp]]"))
    XCTAssertEqual(try disk.file("Ref.md").read(), Data(ref.utf8))
    XCTAssertEqual(try disk.file("Trip.canvas").read(), Data(board.utf8))
    XCTAssertEqual(try disk.file("Base.md").read(), Data("Here ^camp".utf8))
    XCTAssertThrowsError(try disk.file("New.md").read())
  }

  @MainActor func testPinnedTabsSurviveEvictionAndLayoutChanges() throws {
    let disk = try temporaryVault()
    let key = WorkspaceSettings.key(disk.root)
    defer { UserDefaults.standard.removeObject(forKey: key) }
    let library = Library()
    library.root = disk.root
    let names = (0..<10).map { "\($0).md" }
    for path in names { library.index.addNote(path, body: "") }
    for path in names.prefix(8) { library.navigate(path) }
    library.togglePin("1.md")
    library.togglePin("2.md")
    library.moveTab("2.md", by: -1)
    library.closeTab("2.md")
    XCTAssertEqual(library.pinnedTabs, ["2.md", "1.md"])
    XCTAssertFalse(library.canMoveTab("1.md", by: 1))
    library.navigate("8.md")
    XCTAssertFalse(library.tabs.contains("0.md"))
    library.moveTab("8.md", by: -1)
    XCTAssertEqual(library.tabs.last, "7.md")
    XCTAssertEqual(library.selection, "8.md")
    library.restoreTabs(names, root: disk.root, documents: Set(names), selected: "8.md")
    XCTAssertEqual(library.tabs.count, 8)
    XCTAssertEqual(Set(library.tabs).count, 8)
    XCTAssertTrue(library.tabs.contains("8.md"))
    for path in library.tabs { if !library.pinnedTabs.contains(path) { library.togglePin(path) } }
    XCTAssertEqual(library.pinnedTabs.count, 7)
    library.navigate("9.md")
    XCTAssertEqual(library.tabs, library.pinnedTabs + ["9.md"])
  }

  @MainActor func testPinsFollowMovesAndRejectStaleWindowWrites() throws {
    let disk = try temporaryVault()
    let defaults = UserDefaults.standard
    let key = WorkspaceSettings.key(disk.root)
    defer { defaults.removeObject(forKey: key) }
    let old = WorkspaceSettings(bookmarks: ["A.md"], searches: ["tag:work"])
    defaults.set(try JSONEncoder().encode(old), forKey: key)
    let first = Library()
    let other = Library()
    for window in [first, other] {
      window.root = disk.root
      for path in ["A.md", "B.md"] {
        window.index.addNote(path, body: "")
        window.navigate(path)
      }
    }
    first.togglePin("A.md")
    other.togglePin("B.md")
    XCTAssertNotNil(other.error)
    XCTAssertEqual(other.pinnedTabs, ["A.md"])
    WorkspaceSettings.moved(["A.md": "New.md"], root: disk.root)
    other.restoreTabs(["B.md"], root: disk.root, documents: ["B.md"], selected: "B.md")
    other.togglePin("B.md")
    first.restoreTabs([], root: disk.root, documents: ["New.md", "B.md"], selected: nil)
    XCTAssertEqual(first.tabs, ["B.md", "New.md"])
    let settings = WorkspaceSettings.decode(try XCTUnwrap(defaults.data(forKey: key)))
    XCTAssertEqual(settings.bookmarks, ["New.md"])
    XCTAssertEqual(settings.searches, ["tag:work"])
    let damaged = Data("invalid".utf8)
    defaults.set(damaged, forKey: key)
    first.togglePin("B.md")
    XCTAssertEqual(defaults.data(forKey: key), damaged)
  }

  @MainActor func testHistoryAndNamedLayoutRecovery() throws {
    let library = Library()
    for name in ["A.md", "B.md", "C.md"] { library.index.addNote(name, body: "") }
    library.navigate("A.md", fragment: "Start")
    library.navigate("B.md", fragment: "^ref")
    library.navigate("C.md")
    library.travel(forward: false)
    XCTAssertEqual(library.selection, "B.md")
    XCTAssertEqual(library.anchor, "^ref")
    library.travel(forward: true)
    XCTAssertEqual(library.selection, "C.md")
    library.travel(forward: false)
    let disk = try temporaryVault()
    let key = WorkspaceSettings.key(disk.root)
    defer { UserDefaults.standard.removeObject(forKey: key) }
    var settings = WorkspaceSettings()
    settings.locations = [Visit(path: "B.md", fragment: "^ref")]
    settings.layouts = [
      SavedLayout(
        name: "Trip", tabs: library.tabs, selection: library.selection, reference: "C.md",
        query: "", history: library.trail)
    ]
    UserDefaults.standard.set(try JSONEncoder().encode(settings), forKey: key)
    WorkspaceSettings.moved(["B.md": "New.md"], root: disk.root)
    let reopened = WorkspaceSettings.decode(try XCTUnwrap(UserDefaults.standard.data(forKey: key)))
    let restored = try XCTUnwrap(reopened.layouts.first).available(in: ["A.md", "New.md"])
    let missing = try XCTUnwrap(reopened.layouts.first).available(in: ["A.md", "C.md"])
    XCTAssertEqual(missing.history?.current, Visit(path: "A.md", fragment: "Start"))
    XCTAssertEqual(missing.history?.forward, [Visit(path: "C.md")])
    XCTAssertEqual(restored.selection, "New.md")
    XCTAssertEqual(restored.history?.current, Visit(path: "New.md", fragment: "^ref"))
    XCTAssertEqual(restored.history?.current, reopened.locations?.first)
    XCTAssertNil(restored.reference)
    XCTAssertEqual(restored.history?.forward, [])
    XCTAssertEqual(restored.history?.back, [Visit(path: "A.md", fragment: "Start")])
  }
}
