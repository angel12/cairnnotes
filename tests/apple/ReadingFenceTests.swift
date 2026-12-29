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

  func testLinkedImageOpensOuterNote() throws {
    var index = VaultIndex()
    index.addNote("B.md", body: "# Intro")
    index.addAsset("badge.cairnink")
    let line = ReadingLine(
      "**[See ![Map](badge.cairnink) details](B.md#Intro) and [![](i.png)](B.md)**",
      index: index, path: "A.md")
    XCTAssertEqual(String(line.text.characters), "See Map details and B.md")
    XCTAssertTrue(line.text.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
    let links = line.text.runs.compactMap { $0.link }.compactMap { line.drawings[$0] }
    XCTAssertEqual(links.map(\.path), ["B.md", "B.md"])
    XCTAssertEqual(links.map(\.fragment), ["Intro", nil])
    let ordinary = ReadingLine(#"[Release](B.md "![")"#, index: index, path: "A.md")
    XCTAssertTrue(ordinary.drawings.isEmpty)
    let mixed = ReadingLine("**Bold** [map](badge.cairnink) then $x^2$", index: index, path: "A.md")
    XCTAssertEqual(String(mixed.text.characters), "Bold map then x²")
  }

  func testEmbedDistinguishesEmptyAndAbsentFragments() {
    var index = VaultIndex()
    index.addNote("B.md", body: "Body")
    XCTAssertEqual(
      ReadingBlock.parse("![[B]]\n![[B#]]\n![[B#Intro]]", path: "A.md", index: index),
      [.embed("B.md", nil), .embed("B.md", ""), .embed("B.md", "Intro")])
  }
}
