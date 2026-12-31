import SwiftUI

#if os(macOS)
  typealias EditorFont = NSFont
  typealias EditorColor = NSColor
#else
  typealias EditorFont = UIFont
  typealias EditorColor = UIColor
#endif

enum EditorMode: String {
  case source, formatted
  var label: String { self == .source ? "Markdown source" : "Formatted Markdown" }
}

/// Presentation changes attributes only. Native selection, undo, copy and save
/// continue to address the exact same UTF-16 source buffer in either mode.
@MainActor final class MarkdownPresentation {
  var match: NSRange?
  private var paintedMatch: NSRange?
  var folds = Set<NSRange>()
  private var paintedFolds = Set<NSRange>()
  private var markers: [NSRange] = []
  private var active: NSRange?
  private var spans: [MarkdownSpan] = []
  private var mode: EditorMode?
  private var previous: String?
  private var rendering = false

  #if os(macOS)
    private let body = EditorFont.systemFont(ofSize: 16)
    private let foreground = EditorColor.labelColor
    private let muted = EditorColor.secondaryLabelColor
  #else
    private var body: EditorFont { .preferredFont(forTextStyle: .body) }
    private let foreground = EditorColor.label
    private let muted = EditorColor.secondaryLabel
  #endif
  private var mono: EditorFont {
    .monospacedSystemFont(ofSize: body.pointSize * 0.93, weight: .regular)
  }

  func invalidateFonts() { mode = nil }

  func hasPendingEdit(_ text: String) -> Bool {
    mode == .formatted && previous?.utf8.elementsEqual(text.utf8) == false
  }

  func render(_ storage: NSTextStorage, mode newMode: EditorMode, selection: NSRange?) {
    guard !rendering else { return }
    let source = storage.string
    let edited = previous?.utf8.elementsEqual(source.utf8) != true
    if edited { folds.removeAll() }
    if let match, NSMaxRange(match) > storage.length { self.match = nil }
    let oldMatch = paintedMatch
    let matchChanged = oldMatch != match
    if let selection { folds = folds.filter { !$0.covers(selection) } }
    let foldingChanged = folds != paintedFolds
    let changed = mode != newMode || edited || foldingChanged || (matchChanged && oldMatch != nil)
    let lines = activeLines(source, selection: match ?? selection)
    guard changed || matchChanged || active != lines else { return }
    rendering = true
    defer { rendering = false }
    let old = active
    defer { active = lines }
    storage.beginEditing()
    defer { storage.endEditing() }
    defer {
      paintedMatch = match
      if let match {
        storage.addAttribute(.backgroundColor, value: EditorColor.systemOrange.withAlphaComponent(0.5), range: match)
      }
      paintedFolds = folds
      if !folds.isEmpty {
        let collapsed = NSMutableParagraphStyle()
        collapsed.maximumLineHeight = 0.01
        collapsed.lineBreakMode = .byClipping
        for range in folds {
          let line = (source as NSString).lineRange(
            for: NSRange(location: range.location - 1, length: 0))
          storage.addAttribute(.backgroundColor, value: muted.withAlphaComponent(0.15), range: line)
        }
        for range in folds {
          storage.setAttributes(
            [
              .paragraphStyle: collapsed, .font: EditorFont.systemFont(ofSize: 0.01),
              .foregroundColor: EditorColor.clear,
            ], range: range)
        }
      }
    }
    var repaint = NSRange(location: 0, length: 0)
    if changed {
      let next = !edited && mode == newMode ? spans : (newMode == .formatted ? markdownSpans(source: source) : [])
      repaint = NSRange(location: 0, length: storage.length)
      if !foldingChanged, mode == newMode, let previous {
        if !edited, let oldMatch {
          repaint = oldMatch
        } else if oldMatch == nil {
          repaint = changedLines(from: previous, to: source, next: next)
        }
      }
      spans = next
      previous = source
      mode = newMode
      markers.removeAll(keepingCapacity: true)
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineSpacing = newMode == .formatted ? 5 : 3
      paragraph.paragraphSpacing = newMode == .formatted ? 2 : 0
      storage.setAttributes(
        [
          .font: newMode == .formatted ? body : mono, .foregroundColor: foreground,
          .paragraphStyle: paragraph,
        ], range: repaint)
      guard newMode == .formatted else { return }
      for span in spans {
        let range = NSRange(location: Int(span.start), length: Int(span.length))
        if span.style == .delimiter || span.style == .comment {
          markers.append(range)
        } else {
          let part = NSIntersectionRange(range, repaint)
          if part.length > 0 { style(span.style, in: storage, range: part) }
        }
      }
    }
    guard newMode == .formatted else { return }
    let tiny = EditorFont.systemFont(ofSize: 0.01)
    for range in markers {
      let visible = lines.map { NSIntersectionRange($0, range).length > 0 } ?? false
      if NSIntersectionRange(repaint, range).length == 0 && !visible
        && !(old.map { NSIntersectionRange($0, range).length > 0 } ?? false)
      {
        continue
      }
      storage.addAttributes(
        [.font: visible ? mono : tiny, .foregroundColor: visible ? muted : EditorColor.clear],
        range: range)
    }
  }

  // TextKit retains attributes outside a replacement. Reuse them only when both
  // text and parser output agree. A new fence can change distant lines.
  private func changedLines(from old: String, to new: String, next: [MarkdownSpan]) -> NSRange {
    let a = Array(old.utf16)
    let b = Array(new.utf16)
    var start = 0
    while start < min(a.count, b.count), a[start] == b[start] { start += 1 }
    var suffix = 0
    while suffix < min(a.count, b.count) - start, a[a.count - 1 - suffix] == b[b.count - 1 - suffix]
    {
      suffix += 1
    }
    let delta = b.count - a.count
    var end = b.count - suffix
    // Match from both ends so a change in the number of spans stays local.
    var first = 0
    while first < min(spans.count, next.count), spans[first] == next[first],
      spans[first].start + spans[first].length <= start
    { first += 1 }
    var last = 0
    while last < min(spans.count, next.count) - first {
      let before = spans[spans.count - 1 - last]
      let after = next[next.count - 1 - last]
      guard Int(after.start) >= end, Int(before.start) + delta == Int(after.start),
        before.length == after.length, before.style == after.style
      else { break }
      last += 1
    }
    for span in spans[first..<(spans.count - last)] {
      start = min(start, Int(span.start))
      end = max(end, Int(span.start + span.length) + delta)
    }
    for span in next[first..<(next.count - last)] {
      start = min(start, Int(span.start))
      end = max(end, Int(span.start + span.length))
    }
    // The previously revealed markers may have shifted with this edit.
    if let active {
      start = min(start, max(0, active.location + min(0, delta)))
      end = min(b.count, max(end, NSMaxRange(active) + max(0, delta)))
    }
    return (new as NSString).lineRange(for: NSRange(location: start, length: end - start))
  }

  private func activeLines(_ source: String, selection: NSRange?) -> NSRange? {
    guard let selection, selection.location != NSNotFound,
      NSMaxRange(selection) <= source.utf16.count
    else { return nil }
    return (source as NSString).lineRange(for: selection)
  }

  private func style(_ style: MarkdownStyle, in storage: NSTextStorage, range: NSRange) {
    let ink = EditorColor.cairn
    switch style {
    case .heading(let level):
      let scale: [CGFloat] = [1.9, 1.55, 1.32, 1.18, 1.08, 1]
      let weight: EditorFont.Weight = level <= 2 ? .bold : .semibold
      let heading = NSMutableParagraphStyle()
      heading.lineSpacing = 2
      heading.paragraphSpacingBefore = level <= 2 ? 14 : 8
      heading.paragraphSpacing = 4
      let size = body.pointSize * scale[Int(level) - 1]
      storage.addAttribute(
        .font, value: EditorFont.systemFont(ofSize: size, weight: weight), range: range)
      // Paragraph attributes must cover the whole line, including the hidden "#" marker.
      storage.addAttribute(
        .paragraphStyle, value: heading,
        range: (storage.string as NSString).paragraphRange(for: range))
    case .strong, .emphasis:
      // Preserve outer heading sizes and combine nested bold and italic traits.
      storage.enumerateAttribute(.font, in: range) { value, subrange, _ in
        let font = value as? EditorFont ?? body
        #if os(macOS)
          let updated = NSFontManager.shared.convert(
            font, toHaveTrait: style == .strong ? .boldFontMask : .italicFontMask)
        #else
          let traits = font.fontDescriptor.symbolicTraits.union(
            style == .strong ? .traitBold : .traitItalic)
          guard let descriptor = font.fontDescriptor.withSymbolicTraits(traits) else { return }
          let updated = UIFont(descriptor: descriptor, size: font.pointSize)
        #endif
        storage.addAttribute(.font, value: updated, range: subrange)
      }
    case .highlight:
      storage.addAttribute(
        .backgroundColor, value: EditorColor.systemYellow.withAlphaComponent(0.38), range: range)
    case .strike:
      storage.addAttribute(
        .strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
    case .code:
      storage.addAttributes(
        [.font: mono, .backgroundColor: EditorColor.systemGray.withAlphaComponent(0.14)],
        range: range)
    case .metadata: storage.addAttributes([.font: mono, .foregroundColor: muted], range: range)
    case .quote: storage.addAttribute(.foregroundColor, value: muted, range: range)
    case .link:
      storage.addAttributes(
        [.foregroundColor: ink, .underlineStyle: NSUnderlineStyle.single.rawValue], range: range)
    case .listMarker: storage.addAttribute(.foregroundColor, value: ink, range: range)
    case .task(let checked):
      storage.addAttributes(
        [.foregroundColor: checked ? EditorColor.systemGreen : ink, .font: mono], range: range)
    case .delimiter, .comment: break
    }
  }
}
