import XCTest

@testable import Cairn

final class SeamlessSyncTests: XCTestCase {
  func testConflictChoicePreservesBothVersionsAndStableIdentity() throws {
    let id = UUID()
    let file = "Plan.md"
    func note(_ value: String) -> SyncRevision {
      SyncRevision(fileID: id, path: file, bytes: Data(value.utf8))
    }
    let local = note("orchard")
    let remote = note("garden")
    let plan = try SyncPlan.make(
      base: [note("field")], remote: [remote],
      local: [file: local.bytes], parent: UUID(), deleteMissing: false)
    let copy = try XCTUnwrap(plan.conflicts?[file])
    XCTAssertEqual(plan.output.count, 2)
    XCTAssertEqual(plan.output[file], remote.bytes)
    XCTAssertEqual(plan.output[copy], local.bytes)
    let choice = plan.choosingLocal([file])
    XCTAssertEqual(choice.localIDs?[file], id)
    XCTAssertEqual(choice.output[file], local.bytes)
    XCTAssertEqual(choice.output[copy], remote.bytes)
    XCTAssertEqual(choice.result.first { $0.path == file }?.fileID, id)
    XCTAssertTrue(choice.uploads)
    XCTAssertTrue(choice.changes.contains("Upload · Plan.md"))
    XCTAssertFalse(choice.changes.contains("Write locally · Plan.md"))
    XCTAssertEqual(
      try JSONDecoder().decode(SyncPlan.self, from: JSONEncoder().encode(choice)).output,
      choice.output)
  }
}
