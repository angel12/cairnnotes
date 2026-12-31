import ImageIO
import SwiftUI

/// The rendered form of the block at the caret. Finding one only reads the
/// source, so the editor's text, selection and undo history stay untouched.
enum EditorPreview: Equatable {
  struct Row: Equatable, Identifiable {
    let id: Int
    let cells: [String]
  }
  struct Table: Equatable {
    static let rowLimit = 12
    static let columnLimit = 12
    let header: [String]
    let rows: [Row]
    /// Zero is the header. The separator line also counts as the header.
    let caretRow: Int
    let rowCount: Int
    let columnCount: Int

    init(_ cells: [[String]], caretRow: Int) {
      func clip(_ row: [String]) -> [String] {
        row.prefix(Self.columnLimit).map { $0.count > 160 ? String($0.prefix(160)) + "…" : $0 }
      }
      header = clip(cells.first ?? [])
      rowCount = max(0, cells.count - 1)
      columnCount = cells.first?.count ?? 0
      self.caretRow = caretRow
      // Keep the edited row near the top of a long table's short preview.
      let start = rowCount <= 6 ? 1 : max(1, caretRow - 2)
      rows = cells.indices.dropFirst(start).prefix(Self.rowLimit).map {
        Row(id: $0, cells: clip(cells[$0]))
      }
    }

    /// Nil when the preview shows the whole table.
    var excerpt: String? {
      var parts = [String]()
      if rows.count < rowCount, let first = rows.first, let last = rows.last {
        parts.append("Rows \(first.id)–\(last.id) of \(rowCount)")
      }
      if header.count < columnCount {
        parts.append("First \(header.count) of \(columnCount) columns")
      }
      return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
  }
  struct Callout: Equatable {
    let kind: String
    let title: AttributedString
    let text: AttributedString
    /// Nested quotes stay literal, as they do in Reading view.
    let literal: Bool
  }

  case image(String)
  case table(Table)
  case callout(Callout)

  private struct Line {
    let range: NSRange
    let text: String
    var blank: Bool { text.allSatisfy(\.isWhitespace) }
    /// The first character after indentation and quote markers.
    var content: Int {
      range.location + text.prefix { $0 == " " || $0 == "\t" || $0 == ">" }.utf16.count
    }
  }

  /// Parses the note, so call this away from the main actor.
  static func find(
    in source: String, selection: NSRange, path: String, index: VaultIndex
  ) -> Self? {
    let text = source as NSString
    guard selection.location != NSNotFound, selection.location >= 0, selection.length >= 0,
      selection.location <= text.length, selection.length <= text.length - selection.location,
      text.length <= 2_000_000
    else { return nil }
    func before(_ line: Line) -> Line? {
      line.range.location > 0 ? Self.line(in: text, line.range.location - 1) : nil
    }
    func after(_ line: Line) -> Line? {
      let end = NSMaxRange(line.range)
      return end < text.length && end > line.range.location ? Self.line(in: text, end) : nil
    }

    // On an empty line, show the block just finished or the one that follows.
    let current = Self.line(in: text, selection.location)
    let candidates =
      current.blank ? [before(current), after(current)].compactMap { $0 } : [current]
    lazy var spans = markdownSpans(source: source)
    func literal(_ location: Int) -> Bool {
      spans.contains { span in
        let range = NSRange(location: Int(span.start), length: Int(span.length))
        guard NSLocationInRange(location, range), NSMaxRange(range) <= text.length else {
          return false
        }
        switch span.style {
        case .metadata, .comment: return true
        // Inline code can begin a table row. Only a block spans lines here.
        case .code: return text.rangeOfCharacter(from: .newlines, range: range).length > 0
        default: return false
        }
      }
    }

    for candidate in candidates where !candidate.blank {
      guard !Task.isCancelled else { return nil }
      let hasImage = candidate.text.contains("![")
      // Body rows may contain only a single cell without a pipe.
      if source.contains("|") {
        let note = markdownTables(source: source)
        for (range, cells) in zip(note.ranges, note.tables) {
          let start = Int(range.start)
          guard start < NSMaxRange(candidate.range), Int(range.end) > candidate.range.location
          else { continue }
          let prefix = text.substring(
            with: NSRange(location: start, length: max(0, candidate.range.location - start)))
          let row = prefix.filter { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }.count
          return .table(Table(cells, caretRow: max(0, row - 1)))
        }
      }
      if hasImage,
        let image = findImage(
          on: candidate, caret: selection.location, source: source, path: path, index: index,
          literal: literal)
      {
        return .image(image)
      }
      guard candidate.text.hasPrefix(">"),
        let quote = spans.first(where: {
          $0.style == .quote && $0.start <= candidate.range.location
            && candidate.range.location < $0.start + $0.length
        })
      else { continue }
      var above = [Line]()
      while let next = before(above.last ?? candidate), next.range.location >= quote.start,
        next.text.hasPrefix(">")
      {
        above.append(next)
      }
      var lines = Array(above.reversed()) + [candidate]
      let caret = above.count
      while let next = after(lines[lines.count - 1]),
        next.range.location < quote.start + quote.length, next.text.hasPrefix(">")
      {
        lines.append(next)
      }
      if let callout = findCallout(
        lines, caret: caret, path: path, index: index,
        literal: { literal($0) || !allowsMarkdownBlock(source, at: $0) })
      {
        return .callout(callout)
      }
    }
    return nil
  }

  private static func line(in text: NSString, _ location: Int) -> Line {
    let range = text.lineRange(for: NSRange(location: location, length: 0))
    return Line(range: range, text: text.substring(with: range).trimmingCharacters(in: .newlines))
  }

  private static func findImage(
    on line: Line, caret: Int, source: String, path: String, index: VaultIndex,
    literal: (Int) -> Bool
  ) -> String? {
    var best: (path: String, distance: Int)?
    for link in noteLinks(source: source) where link.embed {
      let range = NSRange(location: Int(link.start), length: Int(link.length))
      guard NSIntersectionRange(range, line.range).length > 0 else { continue }
      let distance = max(0, range.location - caret, caret - NSMaxRange(range))
      guard best.map({ distance < $0.distance }) ?? true,
        let target = index.target(link, from: path), VaultIndex.isImage(target),
        !literal(range.location)
      else { continue }
      best = (target, distance)
    }
    return best?.path
  }

  private static func findCallout(
    _ lines: [Line], caret: Int, path: String, index: VaultIndex, literal: (Int) -> Bool
  ) -> Callout? {
    let pattern = #/>\s*\[!([\w-]+)\][+-]?\s*(.*)/#
    guard
      let start = (0...caret).first(where: {
        lines[$0].text.wholeMatch(of: pattern) != nil
      }), !literal(lines[start].content)
    else { return nil }
    var quote = lines[start...].map(\.text).joined(separator: "\n")
    if quote.contains("%%") { quote = readingSource(source: quote) }
    let visible = quote.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    guard let match = visible.first?.wholeMatch(of: pattern) else { return nil }

    let body = visible.dropFirst().map {
      $0.dropFirst().trimmingCharacters(in: .whitespaces)
    }
    var text = body.prefix(40).joined(separator: "\n")
    if body.count > 40 || text.count > 4_000 { text = String(text.prefix(4_000)) + "\n…" }
    let nested = body.contains { $0.hasPrefix(">") }
    func prose(_ value: String) -> AttributedString {
      var text = ReadingLine(value, index: index, path: path, includeNotes: true).text
      // This is a preview, not a place to navigate from.
      for run in text.runs where run.link != nil {
        text[run.range].link = nil
        text[run.range].swiftUI.foregroundColor = .cairn
      }
      return text
    }
    let kind = match.1.lowercased()
    return Callout(
      kind: kind,
      title: match.2.isEmpty
        ? AttributedString(kind.prefix(1).uppercased() + kind.dropFirst())
        : prose(String(match.2.prefix(400))),
      text: nested ? AttributedString(text) : prose(text), literal: nested)
  }

  /// Smaller than the Reading view image, since the preview is short.
  static func thumbnail(_ bytes: Data) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(
      source, 0,
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 1024,
      ] as CFDictionary)
  }
}

/// Place directly below `SourceEditor`, in Formatted mode only.
struct EditorPreviews: View {
  let source: String
  let selection: NSRange
  let index: VaultIndex
  let disk: VaultDisk
  let path: String
  let editTable: () -> Void

  @State private var shown: (path: String, preview: EditorPreview)?
  #if os(iOS)
    @Environment(\.verticalSizeClass) private var height
  #endif

  init(
    source: String, selection: NSRange, index: VaultIndex, disk: VaultDisk, path: String,
    editTable: @escaping () -> Void
  ) {
    self.source = source
    self.selection = selection
    self.index = index
    self.disk = disk
    self.path = path
    self.editTable = editTable
  }

  private struct Request: Equatable {
    let source: String
    let selection: NSRange
    let path: String
    // A new or moved file can change where an embed points.
    let assets: [String]
    let notes: [String]
  }

  private var limit: CGFloat {
    #if os(iOS)
      return height == .compact ? 88 : 180
    #else
      return 240
    #endif
  }

  var body: some View {
    VStack(spacing: 0) {
      if let shown, shown.path == path {
        Divider()
        content(shown.preview).padding(.horizontal, 16).padding(.vertical, 8)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    .task(
      id: Request(
        source: source, selection: selection, path: path, assets: index.assets, notes: index.paths)
    ) {
      // Keep the last preview while typing so the editor doesn't resize on
      // every keystroke.
      do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
      let worker = Task.detached(priority: .userInitiated) { [source, selection, path, index] in
        EditorPreview.find(in: source, selection: selection, path: path, index: index)
      }
      let found = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard !Task.isCancelled else { return }
      if shown?.path != path || shown?.preview != found { shown = found.map { (path, $0) } }
    }
  }

  @ViewBuilder private func content(_ preview: EditorPreview) -> some View {
    switch preview {
    case .image(let target):
      PreviewImage(disk: disk, path: target, stamp: index.stamps[target], limit: limit)
    case .table(let table):
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text(table.excerpt ?? "Table").font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button("Edit table", systemImage: "tablecells", action: editTable)
            .font(.callout).buttonStyle(.borderless).touchTarget()
        }
        PreviewHeight(limit: limit) {
          ScrollView(.vertical) {
            ScrollView(.horizontal) { grid(table) }
          }
        }
      }
    case .callout(let callout):
      PreviewHeight(limit: limit) {
        ScrollView(.vertical) { card(callout) }
      }
    }
  }

  private func grid(_ table: EditorPreview.Table) -> some View {
    Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
      row(table.header, id: 0, table: table)
      ForEach(table.rows) { row($0.cells, id: $0.id, table: table) }
    }
    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.25)))
    .padding(1)
  }

  private func row(_ cells: [String], id: Int, table: EditorPreview.Table) -> some View {
    GridRow {
      ForEach(cells.indices, id: \.self) { column in
        PreviewCell {
          Text(verbatim: cells[column]).font(.callout)
            .fontWeight(id == 0 ? .semibold : .regular).lineLimit(3)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        // Fill the grid cell so the row background has no gaps.
        .frame(minWidth: 44, maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
          id == 0
            ? "Header, column \(column + 1), \(cells[column])"
            : "Row \(id), column \(column + 1), \(cells[column])")
      }
    }
    .background(
      id == table.caretRow
        ? Color.teal.opacity(0.2) : id == 0 ? Color.secondary.opacity(0.1) : Color.clear)
  }

  private func card(_ callout: EditorPreview.Callout) -> some View {
    let style = Self.style(callout.kind)
    return VStack(alignment: .leading, spacing: 6) {
      Label {
        Text(callout.title)
      } icon: {
        Image(systemName: style.symbol).foregroundStyle(style.color).accessibilityHidden(true)
      }.bold()
      if !callout.text.characters.isEmpty {
        Text(callout.text).font(callout.literal ? .callout.monospaced() : .callout)
      }
    }
    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
    .background(style.color.opacity(0.12))
    .overlay(alignment: .leading) { style.color.frame(width: 4) }
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .accessibilityElement(children: .combine)
  }

  /// Obsidian's callout types and aliases. Unknown types look like a note.
  static func style(_ kind: String) -> (symbol: String, color: Color) {
    switch kind {
    case "abstract", "summary", "tldr": ("doc.text", .teal)
    case "info": ("info.circle.fill", .blue)
    case "todo": ("checkmark.circle", .blue)
    case "tip", "hint", "important": ("lightbulb.fill", .teal)
    case "success", "check", "done": ("checkmark.circle.fill", .green)
    case "question", "help", "faq": ("questionmark.circle.fill", .orange)
    case "warning", "caution", "attention": ("exclamationmark.triangle.fill", .orange)
    case "failure", "fail", "missing": ("xmark.circle.fill", .red)
    case "danger", "error": ("bolt.fill", .red)
    case "bug": ("ladybug.fill", .red)
    case "example": ("list.bullet", .purple)
    case "quote", "cite": ("quote.opening", .gray)
    default: ("pencil.circle.fill", .cairn)
    }
  }
}

/// Fits short content exactly and gives long content a fixed ceiling. A plain
/// maximum-height frame would take the full height even for one line.
private struct PreviewHeight: Layout {
  let limit: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let view = subviews.first else { return .zero }
    let ideal = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
    let height = min(ideal.height, limit, proposal.height ?? limit)
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal.width
    return CGSize(width: width, height: max(0, height))
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
  }
}

/// Wraps long cells. A horizontal scroll view proposes no width of its own.
private struct PreviewCell: Layout {
  private func proposal(_ subviews: Subviews) -> ProposedViewSize {
    let ideal = subviews.first?.sizeThatFits(.unspecified).width ?? 0
    return ProposedViewSize(width: min(ideal, 240), height: nil)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    subviews.first?.sizeThatFits(self.proposal(subviews)) ?? .zero
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    subviews.first?.place(at: bounds.origin, proposal: self.proposal(subviews))
  }
}

private struct PreviewImage: View {
  struct Source: Equatable {
    let path: String
    let stamp: VaultIndex.Stamp?
  }
  let disk: VaultDisk
  let path: String
  let stamp: VaultIndex.Stamp?
  let limit: CGFloat
  @State private var loaded: (path: String, image: CGImage?)?

  var body: some View {
    Group {
      if let loaded, loaded.path == path {
        if let image = loaded.image {
          PreviewHeight(limit: limit) {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
              .frame(maxWidth: CGFloat(image.width), alignment: .leading)
              .accessibilityElement().accessibilityLabel(path).accessibilityAddTraits(.isImage)
          }
        } else {
          Label("Can’t preview " + path, systemImage: "photo.badge.exclamationmark")
            .font(.callout).foregroundStyle(.secondary)
        }
      } else {
        Label(path, systemImage: "photo").font(.callout).foregroundStyle(.secondary)
      }
    }
    .task(id: Source(path: path, stamp: stamp)) {
      let image = await Task.detached(priority: .userInitiated) { [disk, path] in
        (try? disk.file(path).read(limit: InkDocument.byteLimit))
          .flatMap(EditorPreview.thumbnail)
      }.value
      if !Task.isCancelled { loaded = (path, image) }
    }
  }
}
