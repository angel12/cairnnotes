import SwiftUI

struct BlockEdit {
  let range: NSRange
  let replacement: String
  let selection: NSRange

  /// Shift complete lines. Keep endpoints on their original content, including
  /// selections ending exactly at the beginning of the following line.
  static func indent(_ source: String, selection: NSRange, outdent: Bool) -> Self? {
    guard Range(selection, in: source) != nil else { return nil }
    let text = source as NSString
    let range = text.lineRange(for: selection)
    var offset = range.location
    var start = selection.location
    var end = NSMaxRange(selection)
    var result = ""
    repeat {
      var next = 0
      var contentEnd = 0
      text.getLineStart(
        nil, end: &next, contentsEnd: &contentEnd,
        for: NSRange(location: offset, length: 0))
      let line = text.substring(with: NSRange(location: offset, length: next - offset))
      let remove =
        outdent ? (line.hasPrefix("\t") ? 1 : line.prefix(2).prefix { $0 == " " }.count) : 0
      let add = !outdent && (selection.length == 0 || contentEnd > offset) ? 2 : 0
      func shift(_ position: Int) -> Int {
        guard position >= offset else { return 0 }
        return add - min(remove, position - offset)
      }
      start += shift(selection.location)
      end += shift(NSMaxRange(selection))
      result += String(repeating: " ", count: add) + line.dropFirst(remove)
      offset = next
    } while offset < NSMaxRange(range)
    guard !result.utf8.elementsEqual(text.substring(with: range).utf8) else { return nil }
    return Self(
      range: range, replacement: result, selection: NSRange(location: start, length: end - start))
  }
}

enum SlashBlock: String, CaseIterable {
  case heading, task, bullet, numbered, quote, callout, code, table, divider
  var template: String {
    switch self {
    case .heading: "## ¦"
    case .task: "- [ ] ¦"
    case .bullet: "- ¦"
    case .numbered: "1. ¦"
    case .quote: "> ¦"
    case .callout: "> [!note] ¦\n> "
    case .code: "```\n¦\n```"
    case .table: "| Column 1 | Column 2 |\n| --- | --- |\n| ¦  |   |"
    case .divider: "***\n¦"
    }
  }

  struct Request: Equatable {
    let range: NSRange
    let matches: [SlashBlock]
  }

  static func request(_ source: String, selection: NSRange) -> Request? {
    guard selection.length == 0, selection.location > 0, Range(selection, in: source) != nil else {
      return nil
    }
    let text = source as NSString
    var start = 0
    var end = 0
    text.getLineStart(&start, end: nil, contentsEnd: &end, for: selection)
    guard start == 0 || [10, 13].contains(text.character(at: start - 1)),
      end == text.length || [10, 13].contains(text.character(at: end)),
      end == selection.location, end > start, end - start <= 10, text.character(at: start) == 47
    else { return nil }
    let range = NSRange(location: start, length: end - start)
    let query = text.substring(with: range).dropFirst().lowercased()
    let matches = allCases.filter { $0.rawValue.hasPrefix(query) }
    guard !matches.isEmpty,
      !markdownSpans(source: source).contains(where: {
        ($0.style == .code || $0.style == .metadata || $0.style == .comment)
          && $0.start <= start && start < $0.start + $0.length
      })
    else { return nil }
    // A lone slash command can be the first cell of a pipe-free table row.
    if source.contains("|"),
      markdownTables(source: source).ranges.contains(where: { $0.start <= start && start < $0.end })
    { return nil }
    // Raw HTML blocks don't emit styling spans. Check whether a Markdown
    // block can actually begin here without changing the native text.
    if source.contains("<") {
      let probe = text.replacingCharacters(in: range, with: "- x")
      guard
        markdownSpans(source: probe).contains(where: {
          $0.style == .listMarker && $0.start == start
        })
      else { return nil }
    }
    return Request(range: range, matches: matches)
  }

  func edit(_ source: String, range: NSRange) -> BlockEdit {
    let text = source as NSString
    let end = NSMaxRange(range)
    let newline = ListContinuation.newline(text, start: range.location, end: end)
    var prefix = ""
    var suffix = ""
    if self == .table {
      // Keep adjacent prose and list items out of the grid.
      let width = newline.utf16.count
      if range.location > 0 {
        let previous = ListContinuation.newline(text, start: range.location, end: text.length)
        let before = range.location - previous.utf16.count
        if before > 0, ![10, 13].contains(text.character(at: before - 1)) {
          prefix = previous
        }
      }
      if end + width < text.length, ![10, 13].contains(text.character(at: end + width)) {
        suffix = newline
      }
    }
    let parts = template.replacingOccurrences(of: "\n", with: newline).components(separatedBy: "¦")
    return BlockEdit(
      range: range, replacement: prefix + parts.joined() + suffix,
      selection: NSRange(
        location: range.location + prefix.utf16.count + parts[0].utf16.count, length: 0))
  }
}

extension EditorSession {
  func applyBlock(_ edit: BlockEdit) {
    guard view.isEditable, !liveComposing, !expandFolds(at: edit.range) else { return }
    #if os(macOS)
      view.breakUndoCoalescing()
    #endif
    insert(edit.replacement, at: edit.range)
    liveSelection = edit.selection
    #if os(macOS)
      view.breakUndoCoalescing()
      view.scrollRangeToVisible(edit.selection)
    #else
      view.scrollRangeToVisible(edit.selection)
    #endif
  }

  @discardableResult
  func indentLines(outdent: Bool, keyboard: Bool = false) -> Bool {
    guard view.isEditable, !liveComposing else { return false }
    #if os(macOS)
      guard view.selectedRanges.count == 1 else { return false }
    #endif
    let selection = liveSelection
    let source = liveText
    if keyboard {
      guard mode == .formatted else { return false }
      if !outdent, !context.findOpen, !context.dismissed,
        let request = SlashBlock.request(source, selection: selection),
        let block = request.matches.first
      {
        applyBlock(block.edit(source, range: request.range))
        return true
      }
      if selection.length == 0 {
        let line = (source as NSString).lineRange(for: selection)
        let content = (source as NSString).substring(with: line).trimmingCharacters(in: .newlines)
        // Tab only needs the marker. Return has stricter rules for quoted
        // content and fences. Probe an empty marker as if typing had begun.
        guard let marker = content.prefixMatch(of: #/^[ \t>]*(?:[-+*]|[0-9]{1,9}[.)])(?:[ \t]+|$)/#)
        else { return false }
        let probe = marker.range.upperBound == content.endIndex ? content + " x" : content
        func isItem(_ prefix: String) -> Bool {
          let range = NSRange(location: line.location, length: content.utf16.count)
          let text = (source as NSString).replacingCharacters(in: range, with: prefix + probe)
          let end = line.location + prefix.utf16.count + probe.utf16.count
          return markdownSpans(source: text).contains {
            $0.style == .listMarker && $0.start >= line.location && $0.start < end
          }
        }
        guard isItem("") else { return false }
        if !outdent && !isItem("  ") { return true }
      }
    }
    guard let edit = BlockEdit.indent(source, selection: selection, outdent: outdent) else {
      return false
    }
    applyBlock(edit)
    return true
  }
}

@MainActor final class EditorContext: ObservableObject {
  @Published var selection: NSRange?
  @Published var slash: SlashBlock.Request?
  var findOpen = false
  var dismissed = false
  private var pending: Task<Void, Never>?
  private var last: NSRange?
  private var revision = -1

  func update(_ range: NSRange?, revision: Int, session: EditorSession) {
    guard range != last || self.revision != revision else { return }
    dismissed = false
    last = range
    self.revision = revision
    pending?.cancel()
    pending = Task { [weak self, weak session] in
      guard !Task.isCancelled, let self, let session else { return }
      selection = range
      slash = nil
      guard let range, range.length == 0, session.liveSelection == range else { return }
      let source = session.liveText
      guard
        let request = await Task.detached(
          priority: .userInitiated,
          operation: {
            SlashBlock.request(source, selection: range)
          }
        ).value, !Task.isCancelled
      else { return }
      slash = request
    }
  }
}

struct BlockTools: View {
  @ObservedObject var context: EditorContext
  let editor: EditorSession
  let source: String
  let index: VaultIndex
  let disk: VaultDisk
  let path: String
  let editTable: () -> Void

  var body: some View {
    if let selection = context.selection {
      if let request = context.slash {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack {
            Button("Dismiss", systemImage: "xmark") {
              context.dismissed = true
              context.slash = nil
            }
            .labelStyle(.iconOnly).touchTarget()
            ForEach(request.matches, id: \.self) { block in
              Button {
                guard editor.liveText.utf8.elementsEqual(source.utf8),
                  editor.liveSelection == selection, editor.mode == .formatted,
                  SlashBlock.request(source, selection: selection) == request
                else { return }
                editor.applyBlock(block.edit(source, range: request.range))
              } label: {
                Text(block.rawValue.capitalized).touchTarget()
              }
            }
          }.padding(.horizontal, 8)
        }.fixedSize(horizontal: false, vertical: true).buttonStyle(.borderless)
      } else {
        EditorPreviews(
          source: source, selection: selection, index: index, disk: disk, path: path,
          editTable: editTable)
      }
    }
  }
}
