import XCTest

@testable import Cairn

final class EditorControlTests: XCTestCase {
  func testShortcutsRespectLegacySettingsAndRejectConflicts() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("j", forKey: "cairn.graphKey")
    let keys = EditorKeys.initial(defaults)
    XCTAssertEqual(keys[.graph], "j")
    XCTAssertEqual(keys.assigning(.highlight, key: "j"), keys)
    let changed = keys.assigning(.graph, key: "-").assigning(.highlight, key: "j")
    XCTAssertNil(changed[.graph])
    XCTAssertEqual(EditorKeys(rawValue: changed.rawValue)?[.highlight], "j")
    XCTAssertNil(EditorKeys(rawValue: "ggbt---"))
    XCTAssertEqual(EditorKeys.standard[.graph], "g")
  }

  #if os(iOS)
    func testToolbarOrderAndHide() throws {
      let empty = try XCTUnwrap(MobileTools(rawValue: ""))
      let tools = empty.toggling(3).toggling(0)
      XCTAssertEqual(tools.actions, [.code, .bold])
      XCTAssertEqual(tools.toggling(3).toggling(3).actions, [.bold, .code])
      XCTAssertEqual(tools.toggling(0).toggling(3), empty)
      XCTAssertNil(MobileTools(rawValue: "99"))
    }

    func testToolbarActionsHaveDistinctIcons() {
      let symbols = MobileTools.choices.map(\.symbol)
      XCTAssertEqual(Set(symbols).count, symbols.count)
      XCTAssertFalse(symbols.contains("command"))
      for symbol in symbols { XCTAssertNotNil(UIImage(systemName: symbol), symbol) }
    }
  #endif

  func testComposeCopiesAndRollback() throws {
    let disk = try temporaryVault()
    let source = "🌲\u{2028}trail\r\n[[B]]"
    let second = "Other\n"
    try disk.create("Dir/A.md", data: Data(source.utf8))
    try disk.create("Dir/B.md", data: Data(second.utf8))
    try disk.create("Elsewhere.md")
    let plan = NoteComposition(
      path: "Dir/A.md", source: source,
      selection: (source as NSString).range(of: "trail"), index: try VaultIndex(disk))
    XCTAssertThrowsError(try plan.output(appending: "Elsewhere.md"))
    XCTAssertThrowsError(try plan.destination("../Public"))
    XCTAssertThrowsError(try plan.destination("Sub/\u{301}Copy"))
    try disk.checkpoint("keep", path: "Dir/Map.md", original: Data(), session: UUID().uuidString)
    XCTAssertThrowsError(try plan.publish(disk, name: "map", appending: nil))
    XCTAssertTrue(disk.hasDraft("Dir/Map.md"))
    XCTAssertThrowsError(try plan.publish(disk, name: "a", appending: nil))
    XCTAssertEqual(try plan.publish(disk, name: "Part", appending: nil), "trail")
    XCTAssertEqual(try disk.file("Dir/Part.md").read(), Data("trail".utf8))
    let merged = try plan.publish(disk, name: "Both.md", appending: "Dir/B.md")
    XCTAssertEqual(merged, source + "\r\n\r\n" + second)
    try disk.trash("Dir/Both.md", expecting: Data(merged.utf8))
    XCTAssertThrowsError(try disk.file("Dir/Both.md").read())
    XCTAssertEqual(try disk.file("Dir/A.md").read(), Data(source.utf8))
    XCTAssertEqual(try disk.file("Dir/B.md").read(), Data(second.utf8))
    try FileManager.default.moveItem(
      at: disk.root.appending(path: "Dir"), to: disk.root.appending(path: "Archive"))
    XCTAssertThrowsError(try plan.publish(disk, name: "Copy", appending: nil))
    XCTAssertFalse(FileManager.default.fileExists(atPath: disk.root.appending(path: "Dir").path))
  }

  func testCompositionRejectsStaleSourcesAndInterruptedPublication() throws {
    let disk = try temporaryVault()
    try disk.create("A.md", data: Data("A".utf8))
    try disk.create("B.md", data: Data("B".utf8))
    let plan = NoteComposition(
      path: "A.md", source: "A", selection: NSRange(location: 0, length: 1),
      index: try VaultIndex(disk))
    try disk.file("B.md").replace(Data("edited".utf8), expecting: Data("B".utf8))
    XCTAssertThrowsError(try plan.publish(disk, name: "New", appending: "B.md"))
    try disk.file("A.md").replace(Data("new".utf8), expecting: Data("A".utf8))
    XCTAssertThrowsError(try plan.publish(disk, name: "New", appending: nil))
    XCTAssertThrowsError(
      try disk.installNew("New.md", data: Data("part".utf8)) {
        throw CancellationError()
      })
    XCTAssertThrowsError(try disk.file("New.md").read())
    XCTAssertEqual(try disk.file("B.md").read(), Data("edited".utf8))
    XCTAssertEqual(try disk.file("A.md").read(), Data("new".utf8))
  }
}
