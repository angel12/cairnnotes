import XCTest

@testable import Cairn

final class VaultTests: XCTestCase {
  private func fixture() throws -> VaultDisk {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let source = try XCTUnwrap(Bundle.main.resourceURL).appending(path: "Vault")
    try FileManager.default.copyItem(at: source, to: dir)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return VaultDisk(root: dir, recoveryRoot: dir.appending(path: ".test-state"))
  }

  func testLocalWorkflows() throws {
    let disk = try fixture()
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
    let disk = try fixture()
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

  func testImageAndDraftConflict() throws {
    let disk = try fixture()
    let bytes = try disk.file("Flag.png").read()
    let path = "North/Camp.md"
    let embed = try disk.paste(bytes, beside: path)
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
    let disk = try fixture()
    try disk.create("Other.md", data: Data("[[Welcome]]".utf8))
    let plan = try VaultIndex(disk).plan(from: "Welcome.md", to: "New.md")
    try disk.checkpoint("unsaved", path: "Pack list.md", original: disk.file("Pack list.md").read())
    let damaged = disk.state.appending(path: "bad.draft")
    try Data([255]).write(to: damaged)
    let journal = disk.state.appending(path: "move.json")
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
    let disk = try fixture()
    let path = disk.root.appending(path: "North").path
    let fm = FileManager.default
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
    let index = try VaultIndex(disk)
    XCTAssertNotNil(index.text["Welcome.md"])
    XCTAssertTrue(index.warnings.contains { $0.contains("North") })
  }

  func testShortestUniqueSuffixWhenMoveShadowsLink() throws {
    let disk = try fixture()
    try disk.create("A/Old/Log.md")
    try disk.create("B/Other.md")
    try disk.create("B/Ref.md", data: Data("[[Log#Today]] [[Other|alias]] [[welcome]]".utf8))
    try disk.move(VaultIndex(disk).plan(from: "B/Other.md", to: "B/Log.md"))
    let index = try VaultIndex(disk)
    XCTAssertEqual(index.text["B/Ref.md"], "[[Old/Log#Today]] [[B/Log|alias]] [[welcome]]")
    XCTAssertEqual(index.backlinks("A/Old/Log.md"), ["B/Ref.md"])
    XCTAssertEqual(index.backlinks("B/Log.md"), ["B/Ref.md"])
  }

  func testBacklinkEditsAndAttachmentMoves() throws {
    let disk = try fixture()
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
    let disk = try fixture()
    let path = "Welcome.md"
    let before = try disk.file(path).read()
    let queue = DraftPipeline()
    var completions = 0
    for text in ["old", "[[Camp]]"] {
      queue.schedule(disk: disk, path: path, original: before, text: text) { links, error in
        XCTAssertNil(error)
        XCTAssertEqual(links.first?.target, "Camp")
        completions += 1
      }
    }
    var warnings: [String] = []
    XCTAssertTrue(disk.drafts(warnings: &warnings).isEmpty)
    for _ in 0..<100 where completions == 0 { try await Task.sleep(for: .milliseconds(25)) }
    XCTAssertEqual(completions, 1)
    XCTAssertEqual(disk.drafts(warnings: &warnings).first?.body, "[[Camp]]")
    queue.schedule(disk: disk, path: path, original: before, text: "new") { _, _ in XCTFail() }
    try queue.flush()
    XCTAssertEqual(disk.drafts(warnings: &warnings).first?.body, "new")
    queue.schedule(disk: disk, path: path, original: before, text: "cancel") { _, _ in XCTFail() }
    try queue.clear(disk: disk, path: path)
    try await Task.sleep(for: .milliseconds(450))
    XCTAssertTrue(disk.drafts(warnings: &warnings).isEmpty)
  }

  @MainActor func testMutationOffMainActor() async throws {
    let library = Library()
    library.root = try fixture().root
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
    let disk = try fixture()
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
