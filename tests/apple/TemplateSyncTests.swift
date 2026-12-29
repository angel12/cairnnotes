import XCTest

@testable import Cairn

final class TemplateSyncTests: XCTestCase {
  private func vault() throws -> VaultDisk {
    let disk = try temporaryVault()
    let key = "capture." + disk.state.lastPathComponent
    let workspace = WorkspaceSettings.key(disk.root)
    addTeardownBlock {
      UserDefaults.standard.removeObject(forKey: key)
      UserDefaults.standard.removeObject(forKey: workspace)
    }
    return disk
  }

  @MainActor func testMenuFollowsSyncAdditionRenameAndDeletion() async throws {
    let disk = try vault()
    let account = try SyncIdentity.account(disk.root)
    let library = Library()
    library.root = disk.root
    let path = "Forms/Day.md"
    library.capture = CaptureSettings(templateFolder: "Forms", dailyTemplate: path)
    try library.capture.save(disk.root)
    try disk.create("A.md") // A fallback to the first document must fail the rename assertions.
    try disk.create("Templates/Other.md")
    try disk.create(path)
    let plan = SyncPlan(parent: nil, target: UUID(), local: [:], result: [], changes: [], warnings: [])
    let preview = SyncPreview(
      plan: plan, history: [], queued: 0, notices: [], access: .editor, needsBaseline: false,
      liveSafe: false, moves: ["Day.md": "Journal.md"])
    let restore = SyncPlan(parent: plan.target, target: UUID(), local: [:], result: [], changes: [], warnings: [])
    library.didInstallSync(disk.root, folder: "Forms", preview: preview, applied: restore)
    XCTAssertEqual(CaptureSettings.load(disk.root).dailyTemplate, path)
    try await library.refreshSyncIndex(disk.root, account: account)
    XCTAssertEqual(library.templates, [path])

    library.navigate(path)
    let delayed = Library()
    delayed.root = disk.root
    try await delayed.refreshSyncIndex(disk.root, account: account)
    delayed.navigate(path)
    delayed.reference = path
    let next = "Forms/Journal.md"
    try disk.move(library.index.plan(from: path, to: next))
    library.didInstallSync(disk.root, folder: "Forms", preview: preview, applied: plan)
    Library.pollingVaults.insert(account)
    try await library.refreshSyncIndex(disk.root, account: account)
    Library.pollingVaults.remove(account)
    XCTAssertEqual(library.selection, path)
    try await library.refreshExternalChanges(disk)
    XCTAssertEqual(library.selection, next)
    XCTAssertEqual(library.templates, [next])
    XCTAssertEqual(library.capture.dailyTemplate, next)

    let finalPath = "Forms/Week.md"
    let second = SyncPreview(
      plan: plan, history: [], queued: 0, notices: [], access: .editor, needsBaseline: false,
      liveSafe: false, moves: ["Journal.md": "Week.md"])
    try disk.move(library.index.plan(from: next, to: finalPath))
    // A full refresh starts after the filesystem move but before sync publishes its map.
    Library.pollingVaults.insert(account)
    defer { Library.pollingVaults.remove(account) }
    let install = VaultReservation(account)
    await install.acquire()
    library.reference = next
    library.open(disk.root, select: library.selection)
    await Task.yield()
    library.didInstallSync(disk.root, folder: "Forms", preview: second, applied: plan)
    install.release()
    // The rest of the network poll must not delay a full refresh.
    for _ in 0..<500 where library.loading { try await Task.sleep(for: .milliseconds(10)) }
    Library.pollingVaults.remove(account)
    XCTAssertFalse(library.loading)
    XCTAssertEqual(library.selection, finalPath)
    XCTAssertEqual(library.reference, finalPath)
    XCTAssertTrue(library.tabs.contains(finalPath))

    try await delayed.refreshExternalChanges(disk)
    XCTAssertEqual(delayed.selection, finalPath)
    XCTAssertEqual(delayed.reference, finalPath)
    XCTAssertTrue(delayed.tabs.contains(finalPath))

    try FileManager.default.removeItem(at: disk.file(finalPath).url)
    library.didInstallSync(disk.root, folder: "Forms", preview: preview, applied: restore)
    try await library.refreshSyncIndex(disk.root, account: account)
    XCTAssertEqual(library.templates, [])
  }

  @MainActor func testLocalRenameReachesOtherWindowBeforeUpload() async throws {
    let disk = try vault()
    try disk.create("A.md")
    try disk.create("Day.md")
    let writer = Library()
    let reader = Library()
    for window in [writer, reader] {
      window.open(disk.root, select: "Day.md")
      for _ in 0..<500 where window.loading { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertEqual(window.selection, "Day.md")
      window.reference = "Day.md"
    }
    let account = try SyncIdentity.account(disk.root)
    Library.pollingVaults.insert(account)
    defer { Library.pollingVaults.remove(account) }
    let plan = try writer.index.plan(from: "Day.md", to: "Week.md")
    writer.perform(moving: plan) { vault in
      try vault.move(plan)
      return plan.to
    }
    for _ in 0..<500 where writer.busy || writer.loading { try await Task.sleep(for: .milliseconds(10)) }
    reader.open(disk.root, select: reader.selection)
    for _ in 0..<500 where reader.loading { try await Task.sleep(for: .milliseconds(10)) }
    for window in [writer, reader] {
      XCTAssertEqual(window.selection, plan.to)
      XCTAssertEqual(window.reference, plan.to)
      XCTAssertEqual(window.tabs, [plan.to])
    }
  }

  @MainActor func testLateUploadCannotMoveAReusedName() async throws {
    let disk = try vault()
    let original = "Forms/Day.md"
    let destination = "Forms/Week.md"
    let bytes = Data("week".utf8)
    try disk.create("A.md")
    try disk.create(destination, data: bytes)
    let version = UUID()
    let upload = SyncPlan(
      parent: nil, target: version, local: ["Week.md": bytes],
      result: [SyncRevision(fileID: UUID(), path: "Week.md", bytes: bytes)], changes: [], warnings: [])
    let preview = SyncPreview(
      plan: upload, history: [], queued: 0, notices: [], access: .editor, needsBaseline: false,
      liveSafe: true, moves: ["Day.md": "Week.md"])
    // Another note takes the old name before acknowledgement or journal replay.
    try disk.create(original, data: Data("day".utf8))
    try CaptureSettings(templateFolder: "Forms", dailyTemplate: original).save(disk.root)
    let reader = Library()
    reader.open(disk.root, select: original)
    for _ in 0..<500 where reader.loading { try await Task.sleep(for: .milliseconds(10)) }
    reader.reference = original
    let replay = upload.recovery(["Day.md": Data("day".utf8), "Week.md": bytes])
    for applied in [upload, replay] {
      reader.didInstallSync(disk.root, folder: "Forms", preview: preview, applied: applied)
      try await reader.refreshExternalChanges(disk)
      XCTAssertEqual(reader.selection, original)
      XCTAssertEqual(reader.reference, original)
      XCTAssertEqual(reader.tabs, [original])
      XCTAssertEqual(CaptureSettings.load(disk.root).dailyTemplate, original)
    }
  }

  @MainActor func testTemplateFollowsExactStoredSpelling() throws {
    let disk = try vault()
    try disk.create("Forms/day.md")
    try CaptureSettings(templateFolder: "Forms", dailyTemplate: "Forms/Day.md").save(disk.root)
    let plan = SyncPlan(
      parent: nil, target: UUID(), local: ["day.md": Data()],
      result: [SyncRevision(fileID: UUID(), path: "day.md", bytes: Data())], changes: [], warnings: [])
    let preview = SyncPreview(
      plan: plan, history: [], queued: 0, notices: [], access: .editor, needsBaseline: false,
      liveSafe: true, moves: ["Day.md": "day.md"])
    Library().didInstallSync(disk.root, folder: "Forms", preview: preview, applied: plan)
    XCTAssertEqual(CaptureSettings.load(disk.root).dailyTemplate, "Forms/day.md")
  }

  func testDailyTemplateFollowsMoveWithoutSavedLayouts() throws {
    let disk = try vault()
    var settings = CaptureSettings(dailyFolder: "Log", dailyTemplate: "Templates/Day.md")
    try settings.save(disk.root)
    try disk.create(settings.dailyTemplate, data: Data("Today is {{date}}".utf8))
    let plan = try VaultIndex(disk).plan(from: settings.dailyTemplate, to: "Templates/New.md")
    try disk.move(plan)
    WorkspaceSettings.moved(plan, root: disk.root)
    settings.dailyTemplate = plan.to
    let saved = CaptureSettings.load(disk.root)
    XCTAssertEqual(saved, settings)
    let stamp = NoteStamp()
    let path = try disk.dailyNote(saved, stamp: stamp)
    XCTAssertEqual(try disk.file(path).read(), Data("Today is \(stamp.day)".utf8))
  }
}
