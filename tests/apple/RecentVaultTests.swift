import XCTest

@testable import Cairn

final class RecentVaultTests: XCTestCase {
  @MainActor func testRememberReopenAndForget() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let base = FileManager.default.temporaryDirectory.appending(path: suite)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: base)
    }
    let first = base.appending(path: "One/Notes")
    let second = base.appending(path: "Two/Notes")
    for url in [first, second] {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    let history = RecentVaults(defaults: defaults)
    XCTAssertNil(history.launchVault)
    try history.remember(first)
    try history.remember(second)
    XCTAssertEqual(RecentVaults(defaults: defaults).launchVault?.id, second.path)
    history.useSampleOnLaunch()
    XCTAssertNil(RecentVaults(defaults: defaults).launchVault)
    XCTAssertEqual(history.entries.count, 2)
    try history.remember(first)
    let restored = RecentVaults(defaults: defaults)
    XCTAssertEqual(restored.launchVault?.id, first.path)
    XCTAssertEqual(restored.entries.map(\.id), [first.path, second.path])
    let entry = try XCTUnwrap(restored.entries.first)
    XCTAssertEqual(restored.title(for: entry), first.path)
    XCTAssertEqual(try entry.resolve().resolvingSymlinksInPath().path,
      first.resolvingSymlinksInPath().path)
    restored.remove(entry)
    let remaining = RecentVaults(defaults: defaults)
    XCTAssertNil(remaining.launchVault)
    XCTAssertEqual(remaining.entries.map(\.id), [second.path])
    XCTAssertEqual(remaining.title(for: try XCTUnwrap(remaining.entries.first)), "Notes")
    XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))

    let renamed = base.appending(path: "Renamed")
    try FileManager.default.moveItem(at: second, to: renamed)
    let oldEntry = try XCTUnwrap(remaining.entries.first)
    try remaining.remember(renamed, replacing: oldEntry)
    XCTAssertEqual(RecentVaults(defaults: defaults).launchVault?.id, renamed.path)
    XCTAssertEqual(RecentVaults(defaults: defaults).entries.map(\.id), [renamed.path])
  }
}
