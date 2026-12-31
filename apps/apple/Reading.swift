import SwiftUI

enum ReadingBlock: Equatable {
  case heading(Int, String)
  case prose(String)
  case item(Int, String, String)
  case literal(String)
  case query(String)
  case callout(String, String, Bool?)
  case diagram([FlowStep])
  case formula(String)
  case image(String)
  case embed(String, String?)
  case notice(String)

  // Skip child sections while their parent is folded, retaining child fold
  // choices when the parent is expanded again.
  static func visible(_ blocks: [Self], folded: Set<Int>) -> [Int] {
    var hidden = Int.max
    return blocks.indices.filter { i in
      if case .heading(let level, _) = blocks[i], level <= hidden {
        hidden = folded.contains(i) ? level : Int.max
        return true
      }
      return hidden == Int.max
    }
  }

  static func parse(_ source: String, path: String, index: VaultIndex) -> [Self] {
    let source = source.contains("%%") ? readingSource(source: source) : source
    let slices = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    let lines = slices.map(String.init)
    // Let the Markdown parser distinguish nested items from indented code.
    let markers = Set(
      markdownSpans(source: source).compactMap { span -> Int? in
        if case .listMarker = span.style { return Int(span.start) }
        return nil
      })
    var blocks = [Self]()
    var i = 0
    if lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") { i = end + 1 }
    while i < lines.count {
      let line = lines[i]
      i += 1
      if line.isEmpty { continue }
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if !markers.isEmpty,
        let match = line.wholeMatch(
          of: #/([ \t]*)([-+*]|[0-9]{1,9}[.)])[ \t]+(?:\[([ xX])\][ \t]+)?(.*)/#),
        markers.contains(slices[i - 1].startIndex.utf16Offset(in: source) + match.1.count)
      {
        let indent = match.1.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let marker =
          match.3.map { $0 == " " ? "☐" : "☑" } ?? (match.2.count == 1 ? "•" : String(match.2))
        blocks.append(.item(indent, marker, String(match.4)))
        continue
      }
      if line.hasPrefix("    ") || line.hasPrefix("\t") {
        blocks.append(.literal(line))
        continue
      }
      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        let fence = trimmed.prefix(while: { $0 == trimmed.first })
        let info = trimmed.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
        // Backtick fences cannot contain backticks in their info string.
        if fence.first == "`", info.contains("`") {
          blocks.append(.prose(line))
          continue
        }
        let start = i
        while i < lines.count {
          let end = lines[i].trimmingCharacters(in: .whitespaces)
          if end.hasPrefix(fence) && end.allSatisfy({ $0 == fence.first }) { break }
          i += 1
        }
        let code = lines[start..<i].joined(separator: "\n")
        if i < lines.count, info == "query",
          !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
          blocks.append(.query(code))
        } else if i < lines.count, info == "mermaid", let steps = FlowStep.parse(code) {
          blocks.append(.diagram(steps))
        } else {
          blocks.append(
            .literal(
              info == "mermaid"
                ? lines[(start - 1)..<min(i + 1, lines.count)].joined(separator: "\n") : code))
        }
        i += 1
      } else if let match = line.wholeMatch(of: #/([#]{1,6}) (.+)/#) {
        blocks.append(.heading(match.1.count, String(match.2)))
      } else if let match = line.wholeMatch(of: #/>\s*\[!([\w-]+)\]([+-]?)\s*(.*)/#) {
        let title = String(match.3.isEmpty ? match.1 : match.3)
        var text = [String]()
        while i < lines.count, lines[i].hasPrefix(">") {
          text.append(String(lines[i].dropFirst()).trimmingCharacters(in: .whitespaces))
          i += 1
        }
        if text.contains(where: { $0.hasPrefix(">") }) {
          blocks.append(.literal(lines[(i - text.count - 1)..<i].joined(separator: "\n")))
          continue
        }
        blocks.append(
          .callout(title, text.joined(separator: "\n"), match.2.isEmpty ? nil : match.2 == "+"))
      } else if trimmed == "$$", let end = lines[i...].firstIndex(of: "$$") {
        let formula = lines[i..<end].joined(separator: "\n")
        blocks.append(
          ReadingMath.supports(formula)
            ? .formula(formula) : .literal(lines[(i - 1)...end].joined(separator: "\n")))
        i = end + 1
      } else if trimmed.hasPrefix("$$"), trimmed.hasSuffix("$$"), trimmed.count > 4 {
        let formula = String(trimmed.dropFirst(2).dropLast(2))
        blocks.append(ReadingMath.supports(formula) ? .formula(formula) : .literal(line))
      } else if trimmed.hasPrefix("!"), let link = noteLinks(source: trimmed).first,
        link.embed, link.start == 0, link.length == trimmed.utf16.count
      {
        if let destination = index.target(link, from: path), VaultIndex.isImage(destination) {
          blocks.append(.image(destination))
        } else if let destination = index.target(link, from: path), VaultIndex.isInk(destination) {
          blocks.append(.prose(line))
        } else if let destination = index.target(link, from: path), index.text[destination] != nil {
          blocks.append(.embed(destination, link.fragment))
        } else {
          blocks.append(.literal(line))
        }
      } else {
        blocks.append(.prose(line))
      }
    }
    return blocks
  }

  static func section(_ blocks: [Self], anchor: String?) -> [Self] {
    guard let anchor, !anchor.isEmpty else { return blocks }
    let key = linkKey(path: anchor.removingPercentEncoding ?? anchor)
    for (i, block) in blocks.enumerated() {
      if case .heading(let level, let title) = block, linkKey(path: title) == key {
        let end =
          blocks[(i + 1)...].firstIndex {
            if case .heading(let n, _) = $0 { return n <= level }
            return false
          } ?? blocks.endIndex
        return Array(blocks[i..<end])
      }
      if key.hasPrefix("^") {
        switch block {
        case .prose(let value), .item(_, _, let value):
          if linkKey(path: value).hasSuffix(" " + key) { return [block] }
        default: break
        }
      }
    }
    return [.notice("Section unavailable · " + anchor)]
  }
}

struct FlowStep: Equatable {
  let from: String
  let to: String
  let vertical: Bool
  var edge: String? = nil
  static func parse(_ source: String) -> [Self]? {
    let lines = source.split(whereSeparator: { $0.isNewline || $0 == ";" }).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    guard let header = lines.first?.wholeMatch(of: #/(?:flowchart|graph) (LR|TD|TB)/#),
      lines.count > 1, lines.count <= 101
    else { return nil }
    var result = [Self]()
    var labels = [String: String]()
    for line in lines.dropFirst() {
      let nodes = line.components(separatedBy: "-->")
      guard nodes.count > 1, nodes.count <= 101 else { return nil }
      var previous: String?
      for node in nodes {
        var node = node.trimmingCharacters(in: .whitespaces)
        var edge: String?
        if previous != nil, node.hasPrefix("|"), let end = node.dropFirst().firstIndex(of: "|") {
          edge = String(node[node.index(after: node.startIndex)..<end])
          node = String(node[node.index(after: end)...])
        }
        guard
          let match = node.trimmingCharacters(in: .whitespaces).wholeMatch(
            of: #/([\w-]+)(?:\[([^\]]+)\])?/#)
        else { return nil }
        let id = String(match.1)
        if let label = match.2 { labels[id] = String(label) }
        if let previous {
          guard result.count < 100 else { return nil }
          result.append(Self(from: previous, to: id, vertical: header.1 != "LR", edge: edge))
        }
        previous = id
      }
    }
    return result.map {
      Self(
        from: labels[$0.from] ?? $0.from, to: labels[$0.to] ?? $0.to, vertical: $0.vertical,
        edge: $0.edge)
    }
  }
}

// Only translate constructs with an unambiguous Unicode representation.
enum ReadingMath {
  // Delimiters must hug their contents. A closing dollar immediately before
  // a digit starts another price, not the end of an equation.
  static func inline(_ source: String) -> String {
    var start: String.Index?
    var cursor = source.startIndex
    var result = ""
    var escaped = false
    for i in source.indices {
      let char = source[i]
      if escaped {
        escaped = false
        continue
      }
      if char == "\\" {
        escaped = true
        continue
      }
      if char.isNewline {
        start = nil
        continue
      }
      guard char == "$" else { continue }
      let after = source.index(after: i)
      let next = after < source.endIndex ? source[after] : nil
      if let opening = start, source.index(after: opening) < i,
        !source[source.index(before: i)].isWhitespace, next?.isNumber != true
      {
        result += source[cursor..<opening]
        let formula = String(source[source.index(after: opening)..<i])
        result += supports(formula) ? display(formula) : String(source[opening...i])
        cursor = after
        start = nil
      } else {
        start = next?.isWhitespace == false && next != "$" ? i : nil
      }
    }
    return result + source[cursor...]
  }

  static func supports(_ source: String) -> Bool {
    !display(source).contains { "\\{}^_$".contains($0) }
  }

  static func display(_ source: String) -> String {
    var text = source
    let symbols = [
      "pi": "π", "theta": "θ", "alpha": "α", "beta": "β", "gamma": "γ", "Delta": "Δ", "infty": "∞",
      "sum": "∑", "int": "∫", "times": "×", "cdot": "·", "pm": "±", "leq": "≤", "geq": "≥",
      "approx": "≈", "leftarrow": "←", "neq": "≠", "rightarrow": "→",
    ]
    for match in source.matches(of: #/\\([A-Za-z]+)/#).reversed() {
      if let symbol = symbols[String(match.1)] {
        text.replaceSubrange(match.range, with: symbol)
      }
    }
    text = text.replacing(#/\\sqrt\{([^{}]+)\}/#) { "√(" + $0.1 + ")" }
    text = text.replacing(#/\\frac\{([^{}]+)\}\{([^{}]+)\}/#) { "(" + $0.1 + ")⁄(" + $0.2 + ")" }
    return text.replacing(#/([_^])(?:\{([0-9+-]+)\}|([0-9]))/#) { match in
      let digits = Array(match.1 == "^" ? "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻" : "₀₁₂₃₄₅₆₇₈₉₊₋")
      return String(
        (match.2 ?? match.3 ?? "").map { digits[$0.wholeNumberValue ?? ($0 == "+" ? 10 : 11)] })
    }
  }
}

struct ReadingView: View {
  @ObservedObject var library: Library
  let path: String
  var body: some View {
    NavigationStack {
      ScrollView {
        ReadingContent(
          root: library.root, index: library.index, path: path, anchor: nil, parents: [],
          draft: library.draftText
        ) {
          target, fragment in
          library.action = nil
          library.navigate(target, fragment: fragment)
        }
        .padding(22).frame(maxWidth: 720, alignment: .leading)
      }.navigationTitle(path)
        .toolbar { Button("Done") { library.action = nil } }
    }.frame(minWidth: 310, idealWidth: 720, minHeight: 410, idealHeight: 650)
      .environment(\.openURL, OpenURLAction { _ in .discarded })
  }
}

struct ReadingTarget: Equatable {
  let path: String
  let section: String
  init(_ path: String, _ anchor: String?) {
    self.path = path
    section = linkKey(path: anchor?.removingPercentEncoding ?? anchor ?? "")
  }
}

private struct ReadingContent: View {
  let root: URL?
  @State private var choice: ReadingLine.Choice?
  let index: VaultIndex
  let path: String
  let anchor: String?
  let parents: [ReadingTarget]
  var draft: String? = nil
  let openDrawing: (String, String?) -> Void
  @State private var blocks = [ReadingBlock]()
  @State private var folded = Set<Int>()
  @State private var toggled = Set<Int>()
  var body: some View {
    LazyVStack(alignment: .leading, spacing: 12) {
      ForEach(ReadingBlock.visible(blocks, folded: folded), id: \.self) { i in
        blockView(i)
      }
    }.confirmationDialog(
      "Choose a note",
      isPresented: Binding(
        get: { choice != nil }, set: { if !$0 { choice = nil } }
      ), titleVisibility: .visible, presenting: choice
    ) { item in
      ForEach(item.paths, id: \.self) { candidate in
        Button(candidate) { openDrawing(candidate, item.fragment) }
      }
    }.task {
      guard let text = draft ?? index.text[path] else {
        blocks = [.notice("Note unavailable")]
        return
      }
      blocks = await Task.detached(priority: .userInitiated) { [path, index, anchor] in
        ReadingBlock.section(ReadingBlock.parse(text, path: path, index: index), anchor: anchor)
      }.value
    }
  }
  private func prose(_ value: String) -> some View {
    let line = ReadingLine(value, index: index, path: path, includeNotes: true)
    return Text(line.text).environment(
      \.openURL,
      OpenURLAction { url in
        if let item = line.choices[url] { choice = item; return .handled }
        guard let destination = line.drawings[url] else { return .discarded }
        openDrawing(destination.path, destination.fragment)
        return .handled
      })
  }
  @ViewBuilder private func blockView(_ i: Int) -> some View {
    switch blocks[i] {
    case .heading(let level, let title):
      Button {
        if !folded.insert(i).inserted { folded.remove(i) }
      } label: {
        Label(title, systemImage: folded.contains(i) ? "chevron.right" : "chevron.down")
          .font(level == 1 ? .title : level == 2 ? .title2 : .headline).bold()
      }.buttonStyle(.plain).padding(.top, 8)
    case .query(let query):
      EmbeddedQuery(query: query, index: index) { openDrawing($0, nil) }.id(query)
    case .literal(let value):
      Text(verbatim: value).font(.system(.body, design: .monospaced)).padding(10).background(
        .secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8)
      ).textSelection(.enabled)
    case .item(let indent, let marker, let value):
      HStack(alignment: .firstTextBaseline) {
        Text(verbatim: marker)
        prose(value).textSelection(.enabled)
      }.padding(.leading, CGFloat(min(indent, 16)) * 8)
    case .prose(let value): prose(value).textSelection(.enabled)
    case .notice(let value): Label(value, systemImage: "info.circle").foregroundStyle(.secondary)
    case .callout(let title, let text, let expanded):
      VStack(alignment: .leading, spacing: 8) {
        if let expanded {
          DisclosureGroup(
            isExpanded: Binding(
              get: { expanded != toggled.contains(i) },
              set: { if $0 == expanded { toggled.remove(i) } else { toggled.insert(i) } })
          ) {
            prose(text)
          } label: {
            prose(title).bold()
          }
        } else {
          Label {
            prose(title)
          } icon: {
            Image(systemName: "info.circle.fill")
          }.bold().foregroundStyle(Color.cairn)
          prose(text)
        }
      }.padding().frame(maxWidth: .infinity, alignment: .leading).background(
        .teal.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    case .formula(let value):
      Text(verbatim: ReadingMath.display(value)).font(.system(.title2, design: .serif)).frame(
        maxWidth: .infinity
      ).padding().textSelection(.enabled)
    case .diagram(let steps):
      ForEach(steps.indices, id: \.self) { j in
        let step = steps[j]
        let layout = step.vertical ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
        layout {
          Text(step.from).padding(10).background(
            .teal.opacity(0.15), in: RoundedRectangle(cornerRadius: 7))
          if let edge = step.edge { Text(verbatim: edge).font(.caption) }
          Image(systemName: step.vertical ? "arrow.down" : "arrow.right")
          Text(step.to).padding(10).background(
            .teal.opacity(0.15), in: RoundedRectangle(cornerRadius: 7))
        }.frame(maxWidth: .infinity)
      }
    case .image(let target):
      if let root {
        InkPhoto(disk: VaultDisk(root: root), path: target).frame(maxHeight: 460)
      } else {
        Text(target)
      }
    case .embed(let target, let fragment):
      let trail = parents + [ReadingTarget(path, anchor)]
      if trail.contains(ReadingTarget(target, fragment)) || parents.count >= 4 {
        Label("Embed cycle or depth limit · " + target, systemImage: "arrow.triangle.2.circlepath")
      } else {
        DisclosureGroup(target) {
          AnyView(
            ReadingContent(
              root: root, index: index, path: target, anchor: fragment, parents: trail,
              openDrawing: openDrawing
            ))
        }.padding().background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
      }
    }
  }
}

// Only links resolved inside this vault can leave the reading sheet.
struct ReadingLine {
  struct Choice {
    let paths: [String]
    let fragment: String?
  }
  var choices: [URL: Choice] = [:]
  var text = AttributedString()
  var drawings: [URL: (path: String, fragment: String?)] = [:]

  init(_ value: String, index: VaultIndex, path: String, includeNotes: Bool = false) {
    func inline(_ source: String, label: Bool = false) -> AttributedString {
      if !label && source.contains("`") { return AttributedString(source) }
      if !label && source.contains("$") { return AttributedString(ReadingMath.inline(source)) }
      var parsed =
        (try? AttributedString(
          markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(source)
      guard source.contains("==") else { return parsed }
      // Foundation removes Markdown escapes, so inspect the original source
      // for escaped equals signs outside code before matching visible text.
      if source.contains("\\=") {
        // Keep the isolated line in paragraph context. A label can start
        // with four spaces or a fence without opening a code block.
        let paragraph = "x " + source
        let prose = NSMutableString(string: paragraph)
        for span in markdownSpans(source: paragraph) where span.style == .code {
          let range = NSRange(location: Int(span.start), length: Int(span.length))
          prose.replaceCharacters(in: range, with: String(repeating: " ", count: range.length))
        }
        if prose.contains("\\=") { return parsed }
      }
      // Hide delimiters inside code without breaking highlights around it.
      // Keep UTF-16 offsets aligned with the attributed text.
      var visible = ""
      for run in parsed.runs {
        let part = String(parsed[run.range].characters)
        visible += run.inlinePresentationIntent?.contains(.code) == true
          ? String(repeating: "\u{fffc}", count: part.utf16.count) : part
      }
      guard !visible.contains("===") else { return parsed }
      for match in visible.matches(of: #/==([^=\r\n]+)==(?!=)/#).reversed() {
        guard !match.1.allSatisfy(\.isWhitespace),
          let range = Range(NSRange(match.range, in: visible), in: parsed)
        else { continue }
        var marked = AttributedString(
          parsed[
            parsed.characters.index(
              range.lowerBound, offsetBy: 2)..<parsed.characters.index(
                range.upperBound, offsetBy: -2)])
        marked.backgroundColor = .yellow.opacity(0.35)
        parsed.replaceSubrange(range, with: marked)
      }
      return parsed
    }
    let raw = value as NSString
    var cursor = 0
    var source = ""
    var labels: [(marker: String, title: AttributedString)] = []
    if includeNotes || value.contains("![") || value.lowercased().contains(".cairnink") {
      for link in noteLinks(source: value) {
        let resolved = index.target(link, from: path)
        let matches =
          resolved == nil && includeNotes && !link.embed
          ? index.ambiguousNotes(link, from: path) : []
        guard let target = resolved ?? matches.first,
          VaultIndex.isInk(target) || (!link.embed && index.text[target] != nil),
          let url = URL(string: "cairn-reading://drawing/\(UUID().uuidString)")
        else { continue }
        let range = NSRange(location: Int(link.start), length: Int(link.length))
        guard range.location >= cursor, NSMaxRange(range) <= raw.length else { continue }
        let markup = String(raw.substring(with: range).dropFirst(link.embed ? 1 : 0))
        // The destination and optional title can themselves contain “![”.
        // Use the parser's UTF-16 boundary, even for nested image labels.
        let prefix = raw.substring(
          with: NSRange(
            location: range.location, length: Int(link.destination - link.start)))
        let imageLabel = !link.wiki && !link.embed && prefix.contains("![")
        guard includeNotes || VaultIndex.isInk(target) || imageLabel else { continue }
        var title: AttributedString
        if link.wiki {
          title = AttributedString(
            String(
              markup.dropFirst(2).dropLast(2).split(separator: "|", maxSplits: 1).last ?? ""))
        } else {
          // Foundation drops emphasis inside links. Parse only the label,
          // whose last ]( before the destination excludes escaped lookalikes.
          guard let close = prefix.range(of: "](", options: .backwards) else { continue }
          let label = String(prefix[..<close.lowerBound].dropFirst(link.embed ? 2 : 1))
          let parsed = inline(label, label: true)
          title = AttributedString()
          for run in parsed.runs {
            let part = parsed[run.range]
            if run.imageURL != nil && part.characters.elementsEqual("\u{fffc}") { continue }
            title += part
          }
          title.imageURL = nil
        }
        if title.characters.isEmpty { title = AttributedString(resolved ?? link.target) }
        if !matches.isEmpty { title = AttributedString("⚠ ") + title }
        source += raw.substring(with: NSRange(location: cursor, length: range.location - cursor))
        title.link = url
        let marker = UUID().uuidString
        labels.append((marker, title))
        source += marker
        if matches.isEmpty {
          drawings[url] = (target, link.fragment)
        } else {
          choices[url] = Choice(paths: matches, fragment: link.fragment)
        }
        cursor = NSMaxRange(range)
      }
    }
    // Parse the whole line so emphasis can span a navigable label.
    source += raw.substring(from: cursor)
    // The code and math fallbacks consume a whole fragment. Keep them
    // local to their side of a link, as in the original drawing renderer.
    if source.contains("$") || source.contains("`") {
      var rest = source[...]
      for (marker, title) in labels {
        guard let range = rest.range(of: marker) else { continue }
        text += inline(String(rest[..<range.lowerBound]))
        text += title
        rest = rest[range.upperBound...]
      }
      text += inline(String(rest))
      return
    }
    let parsed = inline(source)
    var start = parsed.startIndex
    for (marker, title) in labels {
      guard let range = parsed[start...].range(of: marker) else { continue }
      text += parsed[start..<range.lowerBound]
      var styled = title
      if let color = parsed[range].backgroundColor { styled.backgroundColor = color }
      if let outer = parsed[range].inlinePresentationIntent {
        for run in title.runs {
          styled[run.range].inlinePresentationIntent = outer.union(
            run.inlinePresentationIntent ?? [])
        }
      }
      text += styled
      start = range.upperBound
    }
    text += parsed[start...]
  }
}

private struct EmbeddedQuery: View {
  let query: String
  let index: VaultIndex
  let open: (String) -> Void
  @State private var page: SearchPage?
  @State private var expanded = false

  var body: some View {
    DisclosureGroup(isExpanded: $expanded) {
      if let page {
        if let issue = page.issue { Text(issue) } else if page.paths.isEmpty { Text("No matches") }
        ForEach(Array(page.paths.prefix(50)), id: \.self) { path in
          Button {
            open(path)
          } label: {
            VStack(alignment: .leading) {
              Text(verbatim: path)
              if let excerpt = page.contexts[path] { Text(verbatim: excerpt).font(.caption) }
            }
          }
        }
        if page.paths.count > 50 { Text("Showing the first 50 matches.") }
      } else {
        ProgressView()
      }
    } label: {
      Label(query, systemImage: "magnifyingglass")
    }
    .task(id: expanded) {
      guard expanded, page == nil else { return }
      let worker = Task.detached(priority: .userInitiated) { [index, query] in
        index.searchPage(query, limit: 51)
      }
      let result = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      if !Task.isCancelled { page = result }
    }
  }
}
