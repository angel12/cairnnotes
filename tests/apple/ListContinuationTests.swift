import XCTest

@testable import Cairn

final class ListContinuationTests: XCTestCase {
  /// `¦` marks the caret in both strings.
  private func check(
    _ before: String, _ after: String?, file: StaticString = #filePath, line: UInt = #line
  ) {
    let caret = (before as NSString).range(of: "¦", options: .literal).location
    guard caret != NSNotFound else { return XCTFail("No caret", file: file, line: line) }
    let text = (before as NSString).replacingCharacters(
      in: NSRange(location: caret, length: 1), with: "")
    let result = ListContinuation.plan(text, caret: caret).map {
      (text as NSString).replacingCharacters(in: $0.range, with: $0.replacement + "¦")
    }
    XCTAssertEqual(
      result.map { Array($0.utf16) }, after.map { Array($0.utf16) },
      "\(before.debugDescription) became \(result.debugDescription)", file: file, line: line)
  }

  func testContinuesBulletsAndNumbers() {
    check("- a¦", "- a\n- ¦")
    check("* a¦\n* b", "* a\n* ¦\n* b")
    check("+   a¦", "+   a\n+   ¦")
    check("-\ta¦", "-\ta\n-\t¦")
    check("1. a¦", "1. a\n2. ¦")
    check("9) a¦", "9) a\n10) ¦")
    check("09. a¦", "09. a\n10. ¦")
    check("007. a¦", "007. a\n008. ¦")
    check("999999999. a¦", nil)
  }

  func testTasksContinueUnchecked() {
    check("- [ ] a¦", "- [ ] a\n- [ ] ¦")
    check("- [x] a¦", "- [x] a\n- [ ] ¦")
    check("3. [X] a¦", "3. [X] a\n4. [ ] ¦")
    // A link is not a checkbox.
    check("- [x](https://example.com)¦", "- [x](https://example.com)\n- ¦")
  }

  func testPreservesIndentationAndQuotes() {
    check("- a\n  - b¦", "- a\n  - b\n  - ¦")
    check("- a\n\t- b¦", "- a\n\t- b\n\t- ¦")
    check("> - a¦", "> - a\n> - ¦")
    check("> > 1. a¦", "> > 1. a\n> > 2. ¦")
    check(">- [x] a¦", ">- [x] a\n>- [ ] ¦")
  }

  func testPreservesLineEndings() {
    check("- a¦\r\n- b\r\n", "- a\r\n- ¦\r\n- b\r\n")
    check("- a\r\n- b¦", "- a\r\n- b\r\n- ¦")
    check("Text\r\n\r\n- a¦\nEnd", "Text\r\n\r\n- a\n- ¦\nEnd")
    check("- a\r¦\n- b", nil)
  }

  func testSplitsAnItemAtTheCaret() {
    check("- one¦ two", "- one\n- ¦two")
    check("- [x] one ¦two", "- [x] one \n- [ ] ¦two")
    check("- ¦a", "- \n- ¦a")
    check("- 🌲é¦ b", "- 🌲é\n- ¦b")
    // Markdown does not end a line here, although NSString does.
    check("- a\u{2028}b¦", "- a\u{2028}b\n- ¦")
  }

  func testEmptyItemsExitTheList() {
    check("- ¦", "¦")
    check("- a\n- ¦\n- b", "- a\n¦\n- b")
    check("1. a\r\n2. ¦\r\n", "1. a\r\n¦\r\n")
    check("- a\n- [ ] ¦", "- a\n¦")
    check("- a\n- [x]¦", "- a\n¦")
    check("- a\n  - ¦", nil)  // Setext underline inside the first item.
    check("- a\n  - b\n  - ¦", "- a\n  - b\n¦")
    check("> - a\n> - ¦", "> - a\n> ¦")
    check("Text\n- ¦", nil)
    check("> Title\n> - ¦", nil)
    check("- a\n- ¦  ", "- a\n¦")
  }

  func testLeavesMarkersAndOtherTextAlone() {
    check("¦- a", nil)
    check("-¦ a", nil)
    check("- [¦x] a", nil)
    check("- [x]¦ a", nil)
    check("Text¦", nil)
    check("¦", nil)
    check("-¦", nil)
    check("-a¦", nil)
    check("\\- a¦", nil)
    check("- - -¦", nil)
    check("* * *¦", nil)
    check("- a\n  more¦", nil)
    check("Born in\n1984. A year¦", nil)
    check("- - a¦", nil)
    check("- > a¦", nil)
  }

  func testLeavesCodeMetadataAndCommentsAlone() {
    check("```\n- a¦\n```", nil)
    check("~~~\n- a¦", nil)
    check("```\n- ¦\n```", nil)
    check("Text\n\n    - a¦", nil)
    check("- ```swift¦", nil)
    check("- ~~~¦", nil)
    check("-      a¦", nil)
    check("- a\n  ```\n  - b¦\n  ```", nil)
    check("- `a¦b`", nil)
    check("- `ab`¦", "- `ab`\n- ¦")
    check("- ```ab```¦", "- ```ab```\n- ¦")
    check("---\ntags:\n- a¦\n---\n", nil)
    check("---\ntags:\n- ¦\n---\n", nil)
    check("---\ntags:\n- a\n---\n- b¦", "---\ntags:\n- a\n---\n- b\n- ¦")
    check("%%\n- a¦\n%%", nil)
    check("- a %% b¦ %%", nil)
  }

  func testRejectsInvalidCarets() {
    XCTAssertNil(ListContinuation.plan("- a", caret: -1))
    XCTAssertNil(ListContinuation.plan("- a", caret: 4))
    XCTAssertNil(ListContinuation.plan("- a", caret: NSNotFound))
    XCTAssertNil(ListContinuation.plan("- 🌲", caret: 3))
    XCTAssertNil(ListContinuation.plan("- e\u{301}", caret: 3))
  }
}
