import XCTest

@testable import Cairn

final class MemberLabelTests: XCTestCase {
  func testInvitationLabels() {
    let cases: [(String, Bool)] = [
      ("Phone", true), ("Téléphone 山", true), ("👨‍👩‍👧", true), ("Ana\u{202E}x", false),
      ("Admin\u{200B}", false), ("\u{200D}\u{FEFF}", false), ("a\nb", false),
      ("a\u{2028}b", false), ("   ", false), (String(repeating: "a", count: 101), false),
    ]
    for (label, accepted) in cases {
      XCTAssertEqual(ShareMember.acceptsInvitationLabel(label), accepted, label.debugDescription)
    }
  }

  func testDisplayLabels() {
    func shown(_ label: String) -> String {
      ShareMember(id: "a", label: label, role: "viewer", pending: false, expires: 0).displayLabel
    }
    XCTAssertEqual(shown("Ana\u{202E}enohP"), "AnaenohP")
    XCTAssertEqual(shown("\u{2060}\u{FEFF} "), "Unnamed device")
    XCTAssertEqual(shown("👨‍👩‍👧"), "👨‍👩‍👧")
  }
}
