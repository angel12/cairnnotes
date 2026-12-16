import XCTest

@testable import Cairn

/// Any editor may replace a room's history with one checkpoint. A device must
/// keep what it had confirmed and be able to publish it again.
final class LiveCheckpointTests: XCTestCase {
  private func room() throws -> (seed: Replica, mine: Replica, theirs: Replica, all: Replica) {
    let seed = liveSeed(body: "one two three")
    let mine = try edit(state: seed.bytes, body: "one 2 three", name: "")
    let theirs = try edit(state: seed.bytes, body: "one two three four", name: "")
    return (seed, mine, theirs, try merge(state: mine.bytes, remote: theirs.bytes))
  }

  func testACompleteCheckpointIsAdoptedWithoutARepair() throws {
    let (_, mine, _, all) = try room()
    let adopted = try LiveHistory.adopt(checkpoint: all.bytes, confirmed: mine)
    XCTAssertNil(adopted.served)
    XCTAssertEqual(adopted.confirmed.body, all.body)
    // Deleting text is content too: a checkpoint that already has the delete covers it.
    let trimmed = try edit(state: all.bytes, body: "one 2 three", name: "")
    XCTAssertNil(try LiveHistory.adopt(checkpoint: trimmed.bytes, confirmed: all).served)
  }

  func testACheckpointMissingConfirmedEditsKeepsThemAndAsksForARepair() throws {
    let (_, _, theirs, all) = try room()
    let adopted = try LiveHistory.adopt(checkpoint: theirs.bytes, confirmed: all)
    let served = try XCTUnwrap(adopted.served)
    XCTAssertEqual(served.body, theirs.body)
    XCTAssertEqual(adopted.confirmed.body, all.body)
    // The repair is the difference, and it restores the room for a peer that
    // only has the checkpoint.
    let repair = try liveDelta(state: adopted.confirmed.bytes, acknowledged: served.bytes)
    XCTAssertEqual(try merge(state: served.bytes, remote: repair).body, all.body)
    XCTAssertLessThan(repair.count, all.bytes.count)
  }

  func testACheckpointMissingOnlyADeleteAsksForARepair() throws {
    let (_, _, _, all) = try room()
    let trimmed = try edit(state: all.bytes, body: "one 2 three", name: "")
    let adopted = try LiveHistory.adopt(checkpoint: all.bytes, confirmed: trimmed)
    let served = try XCTUnwrap(adopted.served)
    XCTAssertEqual(adopted.confirmed.body, "one 2 three")
    let repair = try liveDelta(state: adopted.confirmed.bytes, acknowledged: served.bytes)
    XCTAssertEqual(try merge(state: served.bytes, remote: repair).body, "one 2 three")
  }

  func testAnUnreadableCheckpointKeepsTheConfirmedCopy() throws {
    let (_, _, _, all) = try room()
    for garbage in [nil, Data(), Data([0xff, 0xff, 0xff, 0xff, 0x0f]), Data("not an update".utf8)] {
      let adopted = try LiveHistory.adopt(checkpoint: garbage, confirmed: all)
      let served = try XCTUnwrap(adopted.served)
      XCTAssertEqual(adopted.confirmed.body, all.body)
      let repair = try liveDelta(state: adopted.confirmed.bytes, acknowledged: served.bytes)
      XCTAssertEqual(try merge(state: liveSeed(body: "").bytes, remote: repair).body, all.body)
    }
  }

  func testAnUpdateWithMissingHistoryIsNotACompleteCheckpoint() throws {
    let (_, mine, _, all) = try room()
    let later = try edit(state: all.bytes, body: all.body + " five", name: "")
    let partial = try liveDelta(state: later.bytes, acknowledged: all.bytes)
    let adopted = try LiveHistory.adopt(checkpoint: partial, confirmed: mine)
    XCTAssertNotNil(adopted.served)
    XCTAssertEqual(adopted.confirmed.body, mine.body)
  }
}
