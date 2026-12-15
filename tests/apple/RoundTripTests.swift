import CryptoKit
import XCTest

@testable import Cairn

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

final class RoundTripTests: XCTestCase {
  func testPrivateExchange() async throws {
    let fields = (ProcessInfo.processInfo.environment["CAIRN_TEST_PAIR"] ?? "")
      .components(separatedBy: ":")
    guard fields.count >= 4, let port = UInt16(fields[0]) else {
      throw XCTSkip("Start paired clients with scripts/roundtrip.sh")
    }
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let key = SymmetricKey(data: SHA256.hash(data: Data(fields[3].utf8)))
    let client = try PrivateSync(
      root: root, port: port, share: fields[1], token: fields[2], key: key)
    let mac = SyncRevision(
      fileID: UUID(uuidString: "52731A51-AF3E-457B-BA05-ADFFBF428A1E")!,
      path: "Journal.md", bytes: Data("Lake 🌲\r\n![[Flag.png]]".utf8))
    let mobile = SyncRevision(
      fileID: UUID(uuidString: "59743845-844A-4D2E-A5D3-6DDC4DEB4072")!,
      path: "Flag.png",
      bytes: try Data(
        contentsOf: XCTUnwrap(Bundle.main.resourceURL).appending(path: "Vault/Flag.png")))
    #if os(macOS)
      try await client.enqueue(mac)
    #else
      try await client.enqueue(mobile)
    #endif
    try await client.push()
    let deadline = Date().addingTimeInterval(90)
    var revisions: [SyncRevision] = []
    while revisions.count < 2 && Date() < deadline {
      if let next = try await client.pullOne() {
        revisions.append(next)
      } else {
        try await Task.sleep(for: .milliseconds(250))
      }
    }
    XCTAssertTrue(revisions.contains(mac))
    XCTAssertTrue(revisions.contains(mobile))
    let pending = await client.pending
    XCTAssertEqual(pending, 0)
  }

  // The sample relay exchange exists only in debug builds of the app.
  #if DEBUG
  @MainActor func testCollaborativeNote() async throws {
    try await checkCoediting(managed: true)
  }

  @MainActor func testPrivateVaultCoediting() async throws {
    try await checkCoediting(managed: false)
  }

  @MainActor private func checkCoediting(managed: Bool) async throws {
    let fields = (ProcessInfo.processInfo.environment["CAIRN_TEST_PAIR"] ?? "")
      .components(separatedBy: ":")
    guard fields.count >= 8 else { throw XCTSkip("Use scripts/roundtrip.sh") }
    // The disposable Mac group is common to both test hosts. Real invitation
    // redemption and distinct device credentials are exercised by vault_restore.py.
    var config: [String: Any] = [
      "share": managed ? fields[fields.count - 2] : fields[1],
      "token": managed ? fields[fields.count - 1] : fields[2],
      "key": Data(SHA256.hash(data: Data(fields[3].utf8))).base64EncodedString(),
      "server": "http://127.0.0.1:" + fields[0],
    ]
    if managed {
      config["owner"] = true
      config["folderOnly"] = true
    }
    let pair = try SyncPair(
      code: JSONSerialization.data(withJSONObject: config).base64EncodedString())
    let state = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: state) }
    let file = SyncRevision(
      fileID: try XCTUnwrap(UUID(uuidString: "6420DF6F-7357-450A-ACB9-8E9683DEC913")),
      path: "Plan.md", bytes: Data("lake".utf8))
    #if os(macOS)
      let name = "Mac"
      let other = "iPad"
      let initial = "🪨lake"
      let caret = 2
      let expected = 7
    #else
      let name = "iPad"
      let other = "Mac"
      let initial = "lake!"
      let caret = 5
      let expected = 2
    #endif
    let report = managed ? try await pair.membership() : nil
    var access: PrivateSync.Access?
    if !managed {
      let transport = try PrivateSync(root: state, server: pair.server, share: pair.share,
        token: pair.token, key: SymmetricKey(data: pair.key))
      _ = try await transport.pullOne()
      access = await transport.access
      XCTAssertEqual(access, .editor)
    }
    let client = try LiveSync(
      pair: pair, report: report, privateAccess: access, version: file.fileID,
      file: file, state: state, name: name)
    let editor = EditorSession()
    var text = initial
    XCTAssertTrue(editor.applyLiveText(text, selection: NSRange(location: caret, length: 0)))
    let deadline = ContinuousClock.now.advanced(by: .seconds(90))
    while ContinuousClock.now < deadline {
      try await client.pull()
      let (merged, selection) = try client.reconcile(text, selection: editor.liveSelection)
      if merged != text {
        XCTAssertTrue(editor.applyLiveText(merged, selection: selection))
        text = merged
      }
      do {
        try await client.publish(caret: editor.liveCaret, length: name == "Mac" ? 2 : 0)
      } catch SyncFault.http(412) {
        continue
      }
      if text == "🪨lake!", let cursor = client.cursors().first(where: { $0.name == other }) {
        XCTAssertTrue(client.streaming)
        XCTAssertEqual(cursor.length, other == "Mac" ? 2 : 0)
        editor.showPeers([
          LivePeer(id: cursor.id, name: cursor.name, offset: cursor.offset, length: cursor.length)
        ])
        XCTAssertEqual(cursor.offset, expected)
        #if os(macOS)
          XCTAssertEqual(editor.view.string, text)
        #else
          XCTAssertEqual(editor.view.text, text)
        #endif
        return
      }
      try await Task.sleep(for: .milliseconds(150))
    }
    XCTFail("Timed out waiting for the other editor and its relative caret")
  }

  @MainActor func testLinkedNote() async throws {
    guard let address = ProcessInfo.processInfo.environment["CAIRN_RELAY"],
      address.hasPrefix("http://127.0.0.1:"), let server = URL(string: address)
    else {
      throw XCTSkip("Start both clients with scripts/roundtrip.sh")
    }
    let resources = try XCTUnwrap(Bundle.main.resourceURL)
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.copyItem(at: resources.appending(path: "Vault"), to: dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = NoteFile(root: dir, url: dir.appending(path: "Welcome.md"))
    let before = try file.read()
    let text = try XCTUnwrap(String(data: before, encoding: .utf8))
    let view = SourceEditor.makeSource()
    #if os(macOS)
      view.string = text
      view.insertText("dawn", replacementRange: (text as NSString).range(of: "sunrise"))
      let edited = view.string
    #else
      view.text = text
      view.selectedRange = (text as NSString).range(of: "lake")
      view.insertText("lake 🌲")
      let edited = try XCTUnwrap(view.text)
    #endif
    let saved = Data(edited.utf8)
    XCTAssertNotEqual(saved, before)
    try file.replace(saved, expecting: before)
    let store = SampleStore(file: file, state: dir.appending(path: ".state"))
    let local = try store.prepare(original: saved, seed: resources.appending(path: "Welcome.yrs"))
    let expected = text.replacingOccurrences(of: "sunrise", with: "dawn").replacingOccurrences(
      of: "lake", with: "lake 🌲")
    let deadline = Date().addingTimeInterval(90)
    var result = try await SampleSync.exchange(local, server: server)
    while result.body != expected && Date() < deadline {
      try await Task.sleep(for: .milliseconds(500))
      result = try await SampleSync.exchange(result, server: server)
    }
    XCTAssertEqual(result.body, expected)
    try store.stage(result, expecting: saved)
    try store.resume()
    XCTAssertFalse(store.pending)
    XCTAssertEqual(
      try merge(state: Data(contentsOf: store.state), remote: result.bytes).body, expected)
    XCTAssertEqual(try file.read(), Data(expected.utf8))
    XCTAssertEqual(
      resolve(
        notes: try scan(root: dir.path), source: "Welcome.md", link: "North/Camp#Map|North camp"),
      "North/Camp.md")
    #if os(macOS)
      print("CAIRN_RESULT " + (try file.read()).base64EncodedString())
    #endif
  }
  #endif
}
