import XCTest

@testable import Cairn

final class VaultTests: XCTestCase {
  private func fixture() throws -> VaultDisk {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let source = try XCTUnwrap(Bundle.main.resourceURL).appending(path: "Vault")
    try FileManager.default.copyItem(at: source, to: dir)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return VaultDisk(root: dir)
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
      "🗺 [[Projects/Deep/New topic#Section|a]] [b](Projects/Deep/New%20topic.md) `[[Ideas/Topic]]`")
    XCTAssertEqual(after.backlinks(next), ["Reader.md"])
    try disk.trash(next)
    let trashed = try XCTUnwrap(disk.trashed().first)
    XCTAssertEqual(trashed.path, next)
    try disk.restore(trashed)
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
    let draft = try XCTUnwrap(disk.drafts().first)
    XCTAssertEqual(try disk.recover(draft), path)
    try file.replace(Data("external".utf8), expecting: before)
    let recovered = try disk.recover(draft)
    XCTAssertNotEqual(recovered, path)
    XCTAssertEqual(try disk.file(recovered).read(), Data("draft".utf8))
    XCTAssertEqual(try file.read(), Data("external".utf8))
    XCTAssertTrue(try disk.drafts().isEmpty)
  }
}
