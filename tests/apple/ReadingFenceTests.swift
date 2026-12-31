import SwiftUI
import XCTest

@testable import Cairn

final class ReadingFenceTests: XCTestCase {
  func testReadingPreservesMarkdownLabelsAndTopRankedChoices() throws {
    var index = VaultIndex()
    for path in ["Archive/Camp.md", "Trips/Camp.md", "Trips/camp.md"] {
      index.addNote(path, body: "")
    }
    let line = ReadingLine(
      #"*[**Camp map**](Camp.md)* and [Map \]( west](Camp.md) and [[CAMP]]"#,
      index: index, path: "Trips/Start.md", includeNotes: true)
    XCTAssertEqual(String(line.text.characters), "Camp map and Map ]( west and ⚠ CAMP")
    let first = try XCTUnwrap(line.text.runs.first)
    XCTAssertTrue(
      first.inlinePresentationIntent?.contains([.stronglyEmphasized, .emphasized]) == true)
    XCTAssertEqual(line.drawings[try XCTUnwrap(first.link)]?.path, "Trips/Camp.md")
    XCTAssertEqual(line.choices.values.first?.paths.sorted(), ["Trips/Camp.md", "Trips/camp.md"])
  }

  func testReadingKeepsStylesAroundLiteralAndEmbeddedImages() throws {
    var index = VaultIndex()
    index.addNote("Camp.md", body: "")
    let line = ReadingLine(
      #"[**Camp** \![west]](Camp.md) [`🌲x==` then ==Trail== ![Map](a.png) `==flag==`](Camp.md)"#,
      index: index, path: "A.md", includeNotes: true)
    XCTAssertEqual(String(line.text.characters), "Camp ![west] 🌲x== then Trail Map ==flag==")
    XCTAssertTrue(
      line.text.runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
    XCTAssertNotNil(line.text[try XCTUnwrap(line.text.range(of: "Trail"))].backgroundColor)
    XCTAssertTrue(line.text.runs.allSatisfy { $0.imageURL == nil })
  }

  func testHighlightsAroundAndAfterCodeInLinkLabels() throws {
    var index = VaultIndex()
    index.addNote("Camp.md", body: "")
    let line = ReadingLine(
      #"[==Use `x` here== and ==there==](Camp.md) [`\==` then ==Trail==](Camp.md)"#,
      index: index, path: "A.md", includeNotes: true)
    XCTAssertEqual(String(line.text.characters), #"Use x here and there \== then Trail"#)
    for word in ["Use", "x", "here", "there", "Trail"] {
      XCTAssertNotNil(line.text[try XCTUnwrap(line.text.range(of: word))].backgroundColor)
    }
    XCTAssertNil(line.text[try XCTUnwrap(line.text.range(of: "and"))].backgroundColor)
    let indented = ReadingLine(
      #"[    \==literal==](Camp.md) [    `\==` ==Trail==](Camp.md)"#,
      index: index, path: "A.md", includeNotes: true)
    XCTAssertEqual(String(indented.text.characters), #"    ==literal==     \== Trail"#)
    XCTAssertNotNil(indented.text[try XCTUnwrap(indented.text.range(of: "Trail"))].backgroundColor)
  }

  func testReadingOffersAmbiguousNotesAndResolvesLocalImages() throws {
    var index = VaultIndex()
    index.addNote("North/Camp.md", body: "# Map")
    index.addNote("South/Camp.md", body: "# Map")
    index.addAsset("Flag.png")
    let source = "[[Camp#Map|Camps]]"
    let line = ReadingLine(source, index: index, path: "A.md", includeNotes: true)
    let url = try XCTUnwrap(line.text.runs.compactMap { $0.link }.first)
    XCTAssertEqual(line.choices[url]?.paths.sorted(), ["North/Camp.md", "South/Camp.md"])
    XCTAssertEqual(line.choices[url]?.fragment, "Map")
    XCTAssertTrue(line.drawings.isEmpty)
    let local = ReadingLine(source, index: index, path: "North/A.md", includeNotes: true)
    XCTAssertEqual(local.drawings.values.first?.path, "North/Camp.md")
    XCTAssertTrue(local.choices.isEmpty)
    XCTAssertEqual(
      ReadingBlock.parse("![[Flag.png]]\n![[Missing.png]]", path: "A.md", index: index),
      [.image("Flag.png"), .literal("![[Missing.png]]")])
  }

  func testStructuredReadingAndSourceFallbacks() throws {
    let index = VaultIndex()
    let source = "- Parent\r\n    - [x] ==**Camp**==\r\n\r\n> [!tip]+ **Weather**\r\n> Windy"
    XCTAssertEqual(
      ReadingBlock.parse(source, path: "A.md", index: index),
      [
        .item(0, "•", "Parent"), .item(4, "☑", "==**Camp**=="),
        .callout("**Weather**", "Windy", true),
      ])
    let line = ReadingLine("==**Camp**==", index: index, path: "A.md")
    XCTAssertEqual(String(line.text.characters), "Camp")
    XCTAssertNotNil(line.text.backgroundColor)
    XCTAssertTrue(line.text.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
    XCTAssertEqual(
      ReadingMath.inline(#"$\pi r^2 \approx 3$ and $\binom{n}{k}$"#),
      #"π r² ≈ 3 and $\binom{n}{k}$"#)
    let chart = "```mermaid\nflowchart LR\nA[Camp] -->|walk| B[Lake]\n```"
    XCTAssertEqual(
      ReadingBlock.parse(chart, path: "A.md", index: index),
      [
        .diagram([FlowStep(from: "Camp", to: "Lake", vertical: false, edge: "walk")])
      ])
    for literal in [
      "    - code", "> [!note]\n> > [!tip]", #"$$\binom{n}{k}$$"#,
      "```mermaid\nflowchart LR\nA --> B\nclick B callback\n```",
    ] {
      XCTAssertEqual(ReadingBlock.parse(literal, path: "A.md", index: index), [.literal(literal)])
    }
  }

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

  func testNoteLinksReadAsLabelsAndNavigate() {
    var index = VaultIndex()
    index.addNote("North/Camp.md", body: "# Map")
    let line = ReadingLine(
      "[[North/Camp#Map|North camp]] · [[Lost]] · `[[North/Camp]]`", index: index, path: "A.md",
      includeNotes: true)
    // Missing notes and code keep their source.
    XCTAssertEqual(
      String(line.text.characters), "North camp · [[Lost]] · `[[North/Camp]]`")
    let links = line.text.runs.compactMap(\.link).compactMap { line.drawings[$0] }
    XCTAssertEqual(links.map(\.path), ["North/Camp.md"])
    XCTAssertEqual(links.map(\.fragment), ["Map"])
  }

  func testEmbedDistinguishesEmptyAndAbsentFragments() {
    var index = VaultIndex()
    index.addNote("B.md", body: "Body")
    XCTAssertEqual(
      ReadingBlock.parse("![[B]]\n![[B#]]\n![[B#Intro]]", path: "A.md", index: index),
      [.embed("B.md", nil), .embed("B.md", ""), .embed("B.md", "Intro")])
  }
}
