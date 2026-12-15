import XCTest

@testable import Cairn

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

final class RoundTripTests: XCTestCase {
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
}
