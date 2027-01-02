import XCTest

@testable import Cairn

final class RecentVaultTests: XCTestCase {
  @MainActor func testRememberReopenAndForget() async throws {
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
    // Consecutive reads of the simulator clock can return the same instant.
    let selected = ContinuousClock.now
    try await history.remember(second, requested: selected)
    try await history.remember(first, requested: selected - .milliseconds(1))
    XCTAssertEqual(RecentVaults(defaults: defaults).launchVault?.id, RecentVault.path(second))
    history.useSampleOnLaunch(requested: selected + .milliseconds(2))
    try await history.remember(first, requested: selected + .milliseconds(1))
    XCTAssertNil(RecentVaults(defaults: defaults).launchVault)
    XCTAssertEqual(history.entries.count, 2)
    try await history.remember(first, requested: selected + .milliseconds(3))
    let restored = RecentVaults(defaults: defaults)
    XCTAssertEqual(restored.launchVault?.id, RecentVault.path(first))
    XCTAssertEqual(restored.entries.map(\.id), [RecentVault.path(first), RecentVault.path(second)])
    let entry = try XCTUnwrap(restored.entries.first)
    XCTAssertEqual(restored.title(for: entry), RecentVault.path(first))
    XCTAssertEqual(try entry.resolve().resolvingSymlinksInPath().path,
      first.resolvingSymlinksInPath().path)
    restored.remove(entry)
    try await restored.remember(first, replacing: entry)
    let remaining = RecentVaults(defaults: defaults)
    XCTAssertNil(remaining.launchVault)
    XCTAssertEqual(remaining.entries.map(\.id), [RecentVault.path(second)])
    XCTAssertEqual(remaining.title(for: try XCTUnwrap(remaining.entries.first)), "Notes")
    XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))

    let renamed = base.appending(path: "Renamed")
    try FileManager.default.moveItem(at: second, to: renamed)
    let oldEntry = try XCTUnwrap(remaining.entries.first)
    try await remaining.remember(renamed, replacing: oldEntry)
    XCTAssertEqual(RecentVaults(defaults: defaults).launchVault?.id, RecentVault.path(renamed))
    XCTAssertEqual(RecentVaults(defaults: defaults).entries.map(\.id), [RecentVault.path(renamed)])
  }

  @MainActor func testLaunchAndMissingVaultFallback() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let folder = FileManager.default.temporaryDirectory.appending(path: suite)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: folder)
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try await RecentVaults(defaults: defaults).remember(folder)
    let history = RecentVaults(defaults: defaults)
    let first = Library()
    first.restoreVault(from: history)
    try await waitForOpen(first)
    XCTAssertNil(first.error)
    XCTAssertEqual(first.currentPath, RecentVault.path(folder))
    XCTAssertNil(history.takeLaunchVault(), "Additional windows should not auto-open the same vault")
    let saved = try XCTUnwrap(history.launchVault)
    try FileManager.default.removeItem(at: folder)

    let restart = Library()
    let restored = RecentVaults(defaults: defaults)
    restart.restoreVault(from: restored)
    try await waitForOpen(restart)
    XCTAssertEqual(restart.root, restart.demo)
    XCTAssertTrue(restart.error?.contains("Open vault") == true)
    XCTAssertNil(RecentVaults(defaults: defaults).launchVault)
    XCTAssertEqual(restored.entries.map(\.id), [saved.id])
  }

  @MainActor func testPinsStayWithTheirVaultWhenSwitchingAndReopening() async throws {
    let first = try temporaryVault()
    let second = try temporaryVault()
    let keys = [first, second].map { WorkspaceSettings.key($0.root) }
    defer { for key in keys { UserDefaults.standard.removeObject(forKey: key) } }
    for disk in [first, second] {
      try disk.create("A.md", data: Data())
      try disk.create("B.md", data: Data())
    }
    let library = Library()
    library.open(first.root, select: "B.md")
    try await waitForOpen(library)
    library.togglePin("B.md")
    XCTAssertEqual(library.pinnedTabs, ["B.md"])
    library.open(second.root, select: "A.md")
    try await waitForOpen(library)
    XCTAssertEqual(library.tabs, ["A.md"])
    XCTAssertTrue(library.pinnedTabs.isEmpty)
    library.open(first.root, select: "A.md")
    try await waitForOpen(library)
    XCTAssertEqual(library.tabs, ["B.md", "A.md"])
    XCTAssertEqual(library.selection, "A.md")
    library.togglePin("B.md")
    library.closeTab("B.md")
    XCTAssertEqual(library.tabs, ["A.md"])
  }

  @MainActor private func waitForOpen(_ library: Library) async throws {
    for _ in 0..<200 where library.loading { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertFalse(library.loading)
  }
}
