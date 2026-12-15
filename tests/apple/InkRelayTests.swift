import CryptoKit
import XCTest

@testable import Cairn

final class InkRelayTests: XCTestCase {
  private let version = UUID()
  private let file = UUID()
  private let peer = UUID()

  private func pair(
    _ settings: [String] = [
      "1", String(repeating: "a", count: 32), String(repeating: "b", count: 64),
    ]
  ) -> SyncPair {
    SyncPair(
      server: URL(string: "http://127.0.0.1:" + settings[0])!, share: settings[1],
      token: settings[2], key: Data(repeating: 29, count: 32))
  }

  func testAuthenticatedFrameAndSnapshotIsolation() throws {
    let saved = InkDocument(pages: [.blank()])
    let bytes = try saved.encoded()
    let base = VaultDisk.digest(bytes)
    let cipher = try InkCipher(pair: pair(), version: version, file: file, base: base)
    let other = try InkCipher(pair: pair(), version: UUID(), file: file, base: base)
    XCTAssertNotEqual(cipher.room, other.room)
    let frame = InkPreviewFrame(
      session: peer, base: base, sequence: 1, payload: .cumulative(.init(pages: [])))
    let encoded = try cipher.seal(.init(frame: frame))
    let value = String(decoding: encoded, as: UTF8.self)
    XCTAssertEqual(try cipher.open(value).frame.session, peer)
    XCTAssertThrowsError(try other.open(value))
    var data = try XCTUnwrap(Data(base64Encoded: encoded))
    data[42] ^= 1
    XCTAssertThrowsError(try cipher.open(data.base64EncodedString()))
    var receiver = InkReception()
    try receiver.accept(
      .init(first: 1, head: 1, ops: [value], presence: [peer.inkPeer]), cipher: cipher, bytes: bytes
    )
    XCTAssertEqual(receiver.projection?.document, saved)
    try receiver.accept(
      .init(first: 0, head: 0, ops: [], presence: [peer.inkPeer, UUID().inkPeer]), cipher: cipher,
      bytes: bytes)
    XCTAssertNil(receiver.projection)
  }

  @MainActor func testPairedPreview() async throws {
    let config = (ProcessInfo.processInfo.environment["CAIRN_TEST_PAIR"] ?? "").components(
      separatedBy: ":")
    guard config.count >= 4 else { throw XCTSkip("Use scripts/roundtrip.sh") }
    let saved = InkDocument(pages: [.blank()])
    let bytes = try saved.encoded()
    let base = VaultDisk.digest(bytes)
    let writer = try InkRelay(
      pair: pair(config), version: version, file: file, base: base, viewer: false)
    let reader = try InkRelay(
      pair: pair(config), version: version, file: file, base: base, viewer: false)
    let stroke = try InkExperiment.document(InkExperiment.drawing(count: 40)).pages[0].strokes[0]
    var changed = saved
    var seed = UInt64(81)
    for i in 0..<850 {
      var copy = stroke
      copy.id = "s" + String(i)
      for j in copy.points.indices {
        for k in 0..<3 {
          seed = seed &* 6_364_136_223_846_793_005 &+ 1
          let v = Double(seed >> 32) / Double(UInt32.max)
          if k == 0 { copy.points[j].force = v }
          if k == 1 { copy.points[j].x += v }
          if k == 2 { copy.points[j].y += v }
        }
      }
      changed.pages[0].strokes.append(copy)
    }
    let full = try XCTUnwrap(InkChange.diff(from: saved, to: changed))
    let envelope = InkEnvelope(
      frame: .init(session: peer, base: base, sequence: 1, payload: .cumulative(full)))
    XCTAssertGreaterThan(try writer.cipher.seal(envelope).count, 1024 * 1024)
    try await writer.publish(envelope)
    var receiver = InkReception()
    func pull() async throws {
      let page = try await reader.pull(peer: receiver.peer, after: receiver.after, force: true)
      try receiver.accept(XCTUnwrap(page), cipher: reader.cipher, bytes: bytes)
    }
    try await pull()
    XCTAssertTrue(reader.streaming)
    let polled = try await reader.poll(peer: peer.inkPeer, after: receiver.after)
    XCTAssertEqual(polled.head, 1)
    XCTAssertTrue(polled.ops.isEmpty)
    XCTAssertEqual(receiver.projection?.document == changed, true)
    var erased = changed
    erased.pages[0].strokes.removeLast()
    let delta = try XCTUnwrap(InkChange.diff(from: changed, to: erased))
    try await writer.publish(
      .init(frame: .init(session: peer, base: base, sequence: 2, payload: .delta(delta))))
    try await pull()
    XCTAssertEqual(receiver.projection?.document == erased, true)
    try await writer.publish(
      .init(
        frame: .init(session: peer, base: base, sequence: 3, payload: .end),
        saved: VaultDisk.digest(try erased.encoded())))
    try await pull()
    XCTAssertEqual(receiver.saved, VaultDisk.digest(try erased.encoded()))
    try await writer.signal("end", peer: peer.inkPeer)
    try await pull()
    XCTAssertNil(receiver.projection)
  }
}

extension InkRelayTests {
  /// The two application test hosts share a disposable private grant. Each
  /// writes a different drawing so the one-writer rule still applies.
  @MainActor func testCrossPlatformInkPreview() async throws {
    let fields = (ProcessInfo.processInfo.environment["CAIRN_TEST_PAIR"] ?? "")
      .components(separatedBy: ":")
    guard fields.count >= 8 else { throw XCTSkip("Use scripts/roundtrip.sh") }
    let bytes = try Data(
      contentsOf: XCTUnwrap(
        Bundle(for: Self.self).url(forResource: "Example", withExtension: "cairnink")))
    let saved = try InkDocument.read(bytes)
    let digest = VaultDisk.digest(bytes)
    let version = try XCTUnwrap(UUID(uuidString: "B41CB73E-FC0A-4870-8321-5199751C2031"))
    let mac = try XCTUnwrap(UUID(uuidString: "380AC997-F54F-45CC-91B7-6BEDABEC7FBC"))
    let ipad = try XCTUnwrap(UUID(uuidString: "D9DA67CA-8FDF-4133-8E74-D3B74D9888C9"))
    #if os(macOS)
      let (local, remote) = (mac, ipad)
    #else
      let (local, remote) = (ipad, mac)
    #endif
    func edited(_ id: UUID) -> InkDocument {
      var document = saved
      document.pages[0].strokes[0].transform[4] += 7.25
      var marker = document.pages[0].strokes[1]
      marker.id = id.inkPeer
      document.pages[0].strokes.append(marker)
      return document
    }
    let writer = try InkRelay(
      pair: pair(fields), version: version, file: local, base: digest, viewer: false)
    let reader = try InkRelay(
      pair: pair(fields), version: version, file: remote, base: digest, viewer: false)
    let change = try XCTUnwrap(InkChange.diff(from: saved, to: edited(local)))
    try await writer.publish(
      .init(frame: .init(session: peer, base: digest, sequence: 1, payload: .cumulative(change))))
    var receiver = InkReception()
    let deadline = ContinuousClock.now.advanced(by: .seconds(90))
    var heartbeat = ContinuousClock.now
    while ContinuousClock.now < deadline {
      if ContinuousClock.now >= heartbeat {
        try await writer.signal("ping", peer: peer.inkPeer)
        heartbeat = .now.advanced(by: .seconds(3))
      }
      if let page = try await reader.pull(peer: "", after: 0), !page.ops.isEmpty {
        try receiver.accept(page, cipher: reader.cipher, bytes: bytes)
        break
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(receiver.projection?.document, edited(remote))
    let received = try XCTUnwrap(receiver.projection?.document)
    _ = try InkExperiment.render(received)
  }
}
