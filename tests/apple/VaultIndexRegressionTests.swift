import XCTest

@testable import Cairn

final class VaultIndexRegressionTests: XCTestCase {
  func testWikiRenameEscapesLiteralFragmentsAndPercentSequences() throws {
    let disk = try temporaryVault()
    try disk.create("Old.md")
    try disk.create("A.md")
    try disk.create("Ref.md", data: Data("[[Old#Heading|Alias]]".utf8))
    var previous = "Old.md"
    for (next, expected) in [
      ("Café 山 & (Rose)! 🌲.md", "[[Café 山 & (Rose)! 🌲#Heading|Alias]]"),
      ("Q&A [2].md", "[[Q&A %5B2%5D#Heading|Alias]]"),
      ("50% off.md", "[[50% off#Heading|Alias]]"),
      ("A#B.md", "[[A%23B#Heading|Alias]]"),
      ("Literal%20space.md", "[[Literal%2520space#Heading|Alias]]"),
      ("Other#Name.md", "[[Other%23Name#Heading|Alias]]"),
    ] {
      try disk.move(VaultIndex(disk).plan(from: previous, to: next))
      let after = try VaultIndex(disk)
      XCTAssertEqual(after.text["Ref.md"], expected)
      XCTAssertEqual(after.backlinks(next), ["Ref.md"])
      XCTAssertEqual(after.backlinks("A.md"), [])
      previous = next
    }
  }

  func testReadOnlyRefreshPreservesIncompatibleDrawingAndArchiveAction() throws {
    let disk = try temporaryVault()
    let path = "Draft.cairnink"
    let saved = try exampleInk()
    try disk.create(path, data: saved)
    let session = UUID().uuidString
    try disk.checkpoint("unreadable", path: path, original: saved, session: session)
    let before = try disk.draftDigest(path, session: session)
    for recover in [true, false] {
      let index = try VaultIndex(disk, recoverDrafts: recover)
      XCTAssertTrue(index.drafts.isEmpty)
      XCTAssertEqual(index.incompatibleDrawings[path], before)
      XCTAssertEqual(try disk.draftDigest(path, session: session), before)
      XCTAssertEqual(try disk.file(path).read(), saved)
    }
    try disk.archiveDrawingDraft(path, expecting: before)
    XCTAssertTrue(try VaultIndex(disk, recoverDrafts: false).incompatibleDrawings.isEmpty)
  }

  func testNewCollectionRelinksNotesAndUsesStoredFolderSpelling() throws {
    let disk = try temporaryVault()
    try disk.folder("Notes")
    try disk.create("Ref.md", data: Data("[[Trail.canvas]]".utf8))
    var index = try VaultIndex(disk)
    XCTAssertEqual(index.search("is:orphan"), ["Ref.md"])
    let alias = disk.root.appending(path: "notes")
    let folder = FileManager.default.fileExists(atPath: alias.path) ? "notes" : "Notes"
    let path = try CollectionFile.canvas.create(folder + "/Trail", in: disk.root)
    XCTAssertEqual(path, "Notes/Trail.canvas")
    index.addAsset(path)
    XCTAssertTrue(VaultIndex.storedExactly(path, root: disk.root))
    XCTAssertEqual(index.backlinks(path), ["Ref.md"])
    XCTAssertEqual(index.search("links:Trail.canvas"), ["Ref.md"])
    XCTAssertEqual(index.search("is:orphan"), [])
    XCTAssertEqual(index.matchesRebuild(try VaultIndex(disk)), [])

    // A second namesake also invalidates previously unambiguous links.
    index.addAsset(try CollectionFile.canvas.create("Other/Trail", in: disk.root))
    XCTAssertEqual(index.backlinks(path), [])
    XCTAssertEqual(index.search("is:orphan"), ["Ref.md"])
    XCTAssertEqual(index.matchesRebuild(try VaultIndex(disk)), [])
  }
}
