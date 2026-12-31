import Foundation

/// Plans what Return does inside a Markdown list. Nil means an ordinary newline.
enum ListContinuation {
  static func looksLikeItem(_ line: String) -> Bool {
    ListLine(Array(line.utf16)) != nil
  }

  /// `caret` and the returned range are UTF-16. After the edit the caret belongs
  /// at the end of the replacement. Callers handle selections and marked text.
  static func plan(_ text: String, caret: Int) -> (range: NSRange, replacement: String)? {
    let note = text as NSString
    guard caret >= 0, caret <= note.length else { return nil }
    if caret > 0, caret < note.length {
      let previous = note.character(at: caret - 1)
      guard !(previous == Unit.cr && note.character(at: caret) == Unit.lf),
        note.rangeOfComposedCharacterSequence(at: caret).location == caret
      else { return nil }
    }
    // NSString also breaks lines at U+2028 and U+0085, which Markdown does not.
    var start = caret
    while start > 0, !Unit.isBreak(note.character(at: start - 1)) { start -= 1 }
    var end = caret
    while end < note.length, !Unit.isBreak(note.character(at: end)) { end += 1 }

    let units = Array(note.substring(with: NSRange(location: start, length: end - start)).utf16)
    guard let line = ListLine(units), caret - start >= line.earliestCaret else { return nil }

    // A single dash can underline a setext heading. Never turn that into a list.
    if line.isEmpty, units[line.marker.lowerBound] == 45,
      markdownSpans(source: text).contains(where: {
        guard case .heading = $0.style else { return false }
        let marker = UInt64(start + line.marker.lowerBound)
        return $0.start <= marker && marker < $0.start + $0.length
      })
    {
      return nil
    }
    // An empty item can parse as plain text. Ask the
    // parser about the item it would become once it has some content.
    var probe =
      line.isEmpty
      ? note.replacingCharacters(in: NSRange(location: end, length: 0), with: "x") : text
    // A tab can straddle a parent item's indentation boundary. Expand
    // prefix tabs to Markdown columns only for the parser, never on disk.
    let prefix = units[..<line.marker.lowerBound]
    var extra = 0
    if prefix.contains(Unit.tab) {
      var expanded = ""
      for (offset, unit) in prefix.enumerated() {
        if unit == Unit.tab {
          let width = 4 - (offset + extra) % 4
          expanded += String(repeating: " ", count: width)
          extra += width - 1
        } else {
          expanded += unit == Unit.space ? " " : ">"
        }
      }
      probe = (probe as NSString).replacingCharacters(
        in: NSRange(location: start, length: prefix.count), with: expanded)
    }
    let spans = markdownSpans(source: probe)
    guard
      spans.contains(where: {
        $0.style == .listMarker && $0.start == UInt64(start + line.marker.lowerBound + extra)
          && $0.length == UInt64(line.marker.count)
      })
    else { return nil }

    if line.isEmpty {
      return (NSRange(location: start + line.quoteEnd, length: end - start - line.quoteEnd), "")
    }

    let position = UInt64(caret + extra)
    guard
      !spans.contains(where: {
        ($0.style == .code || $0.style == .metadata || $0.style == .comment)
          && $0.start < position && position < $0.start + $0.length
      }),
      let prefix = line.nextPrefix(units)
    else { return nil }
    // Spaces after the caret would otherwise widen the new item's indentation.
    let rest = Unit.skipBlanks(units, from: caret - start)
    return (
      NSRange(location: caret, length: start + rest - caret),
      newline(note, start: start, end: end) + prefix
    )
  }

  /// The line's own ending, else the one before it.
  static func newline(_ note: NSString, start: Int, end: Int) -> String {
    if end < note.length {
      guard note.character(at: end) == Unit.cr else { return "\n" }
      return end + 1 < note.length && note.character(at: end + 1) == Unit.lf ? "\r\n" : "\r"
    }
    guard start > 0 else { return "\n" }
    guard note.character(at: start - 1) == Unit.lf else { return "\r" }
    return start > 1 && note.character(at: start - 2) == Unit.cr ? "\r\n" : "\n"
  }
}

private enum Unit {
  static let tab: UInt16 = 0x09
  static let lf: UInt16 = 0x0A
  static let cr: UInt16 = 0x0D
  static let space: UInt16 = 0x20

  static func isBreak(_ unit: UInt16) -> Bool { unit == lf || unit == cr }
  static func isBlank(_ unit: UInt16) -> Bool { unit == space || unit == tab }
  static func isDigit(_ unit: UInt16) -> Bool { (0x30...0x39).contains(unit) }

  static func skipBlanks(_ line: [UInt16], from start: Int) -> Int {
    line[start...].firstIndex { !isBlank($0) } ?? line.count
  }

  /// The end of a list marker at `start`, which a blank or the line's end must follow.
  static func markerEnd(_ line: [UInt16], from start: Int) -> Int? {
    let digits = line[start...].prefix(while: isDigit).count
    let mark = start + digits
    guard mark < line.count, digits <= 9 else { return nil }
    let accepted = digits == 0 ? "-+*".utf16.contains(line[mark]) : ".)".utf16.contains(line[mark])
    guard accepted, mark + 1 == line.count || isBlank(line[mark + 1]) else { return nil }
    return mark + 1
  }
}

/// One line that starts with a list marker. All offsets are UTF-16 within the line.
private struct ListLine {
  /// After the last leading `>` and its optional space, or zero.
  let quoteEnd: Int
  let marker: Range<Int>
  /// The end of the blanks after the marker, before any checkbox.
  let paddingEnd: Int
  let isTask: Bool
  let isEmpty: Bool
  /// Return before this offset would split the item's own syntax.
  let earliestCaret: Int

  init?(_ line: [UInt16]) {
    var quoteEnd = 0
    var at = Unit.skipBlanks(line, from: 0)
    while at < line.count, line[at] == UInt16(ascii: ">") {
      at += 1
      quoteEnd = at < line.count && line[at] == Unit.space ? at + 1 : at
      at = Unit.skipBlanks(line, from: at)
    }
    guard let markerEnd = Unit.markerEnd(line, from: at), markerEnd < line.count else { return nil }
    self.quoteEnd = quoteEnd
    marker = at..<markerEnd
    paddingEnd = Unit.skipBlanks(line, from: markerEnd)
    guard paddingEnd < line.count else {
      isTask = false
      isEmpty = true
      earliestCaret = markerEnd + 1
      return
    }

    // Wider padding makes the content an indented code block.
    let padding = line[markerEnd..<paddingEnd]
    guard
      padding.elementsEqual([Unit.tab])
        || (padding.count <= 4 && padding.allSatisfy { $0 == Unit.space })
    else { return nil }

    let box = line[paddingEnd...].prefix(3)
    let boxEnd = paddingEnd + 3
    isTask =
      ["[ ]", "[x]", "[X]"].contains { box.elementsEqual($0.utf16) }
      && (boxEnd == line.count || Unit.isBlank(line[boxEnd]))
    if isTask {
      let content = Unit.skipBlanks(line, from: boxEnd)
      isEmpty = content == line.count
      earliestCaret = isEmpty ? boxEnd : content
    } else {
      // Leave an item that directly opens a quote, another list or a fence alone.
      guard line[paddingEnd] != UInt16(ascii: ">"),
        Unit.markerEnd(line, from: paddingEnd) == nil,
        !Self.opensFence(line[paddingEnd...])
      else { return nil }
      isEmpty = false
      earliestCaret = paddingEnd
    }
  }

  private static func opensFence(_ content: ArraySlice<UInt16>) -> Bool {
    let tick = UInt16(ascii: "`")
    guard let first = content.first, first == tick || first == UInt16(ascii: "~") else {
      return false
    }
    let info = content.drop { $0 == first }
    // A backtick later in the line makes this inline code instead.
    return content.count - info.count >= 3 && (first != tick || !info.contains(tick))
  }

  /// Everything before the next item's content, or nil past Markdown's nine digits.
  func nextPrefix(_ line: [UInt16]) -> String? {
    func string(_ range: Range<Int>) -> String { String(decoding: line[range], as: UTF16.self) }
    var next = string(marker)
    if marker.count > 1 {
      let digits = next.dropLast()
      guard let number = Int(digits) else { return nil }
      let value = String(number + 1)
      guard value.count <= 9 else { return nil }
      // Keep the width of zero-padded numbers.
      let zeros = String(repeating: "0", count: max(0, digits.count - value.count))
      next = zeros + value + next.suffix(1)
    }
    return string(0..<marker.lowerBound) + next + string(marker.upperBound..<paddingEnd)
      + (isTask ? "[ ] " : "")
  }
}

extension UInt16 {
  fileprivate init(ascii scalar: Unicode.Scalar) { self = UInt16(UInt8(ascii: scalar)) }
}
