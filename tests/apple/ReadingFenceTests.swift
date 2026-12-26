import XCTest

@testable import Cairn

final class ReadingFenceTests: XCTestCase {
  func testBacktickSpanLeavesFollowingHeadingAndProseVisible() {
    let span = "```abc```"
    let index = VaultIndex()
    let blocks = ReadingBlock.parse(span + "\n# Heading\nText", path: "A.md", index: index)
    XCTAssertEqual(blocks, [.prose(span), .heading(1, "Heading"), .prose("Text")])
    XCTAssertEqual(String(ReadingLine(span, index: index, path: "A.md").text.characters), span)
    XCTAssertEqual(
      ReadingBlock.parse("````swift\n```\n````\n~~~`lang`\nx\n~~~", path: "A.md", index: index),
      [.literal("```"), .literal("x")])
  }

  func testEmbedDistinguishesEmptyAndAbsentFragments() {
    var index = VaultIndex()
    index.addNote("B.md", body: "Body")
    XCTAssertEqual(
      ReadingBlock.parse("![[B]]\n![[B#]]\n![[B#Intro]]", path: "A.md", index: index),
      [.embed("B.md", nil), .embed("B.md", ""), .embed("B.md", "Intro")])
  }
}
