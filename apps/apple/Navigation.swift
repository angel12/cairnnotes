import SwiftUI

struct Visit: Codable, Hashable {
  var path: String
  var fragment: String?
  var title: String { path + (fragment.map { "#" + $0 } ?? "") }
}

struct NavigationTrail: Codable, Equatable {
  var back = [Visit]()
  var forward = [Visit]()
  var current: Visit?

  mutating func visit(_ next: Visit?) {
    guard current != next else { return }
    if let current {
      back.append(current)
      if back.count > 100 { back.removeFirst() }
    }
    current = next
    forward = []
  }

  // A missing visit after a refresh isn't a new navigation. Keep both stacks.
  mutating func reconcile(_ path: String?) {
    guard current?.path != path else { return }
    guard current == nil, let path else { return visit(path.map { Visit(path: $0) }) }
    if back.last?.path == path {
      current = back.popLast()
    } else if forward.last?.path == path {
      current = forward.popLast()
    } else {
      current = Visit(path: path)
    }
  }

  mutating func remap(_ follow: (String) -> String, valid: Set<String>? = nil) {
    func mapped(_ visit: Visit) -> Visit? {
      let path = follow(visit.path)
      guard valid?.contains(path) != false else { return nil }
      return Visit(path: path, fragment: visit.fragment)
    }
    current = current.flatMap(mapped)
    back = back.compactMap(mapped)
    forward = forward.compactMap(mapped)
  }
}

extension Library {
  func travel(forward: Bool) {
    var next = trail
    let stack = forward ? \NavigationTrail.forward : \NavigationTrail.back
    let opposite = forward ? \NavigationTrail.back : \NavigationTrail.forward
    let documents = Set(index.documents)
    // Notes in the other pane stay there. Keep their visits in order without going to them.
    var passed: [Visit] = []
    while let visit = next[keyPath: stack].popLast() {
      guard documents.contains(visit.path), visit != next.current else { continue }
      if isShownElsewhere(visit.path) {
        passed.append(visit)
        continue
      }
      if let current = next.current { next[keyPath: opposite].append(current) }
      next[keyPath: opposite] += passed
      guard select(visit.path, fragment: visit.fragment) else { return }
      next.current = visit
      trail = next
      search = ""
      return
    }
    next[keyPath: stack] += passed.reversed()
    trail = next
  }

  func canTravel(forward: Bool, in pane: NotePane) -> Bool {
    (forward ? pane.trail.forward : pane.trail.back).contains {
      !isShownElsewhere($0.path, than: pane.id)
    }
  }
}

extension VaultIndex {
  // A quick creation is deliberately narrower than New note. Never pick a
  // folder or a spelling on the user's behalf when a name already exists.
  func quickCreation(_ input: String) -> String? {
    let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, !name.contains(where: { "/#%[]|.".contains($0) }),
      let path = try? VaultDisk.notePath(name), VaultDisk.acceptsPath(path)
    else { return nil }
    let key = linkKey(path: name)
    for candidate in paths + assets + folders {
      let leaf = (candidate as NSString).lastPathComponent
      if linkKey(path: (leaf as NSString).deletingPathExtension) == key
        || linkKey(path: leaf) == key
      {
        return nil
      }
    }
    guard !aliases.values.contains(where: { names in names.contains { linkKey(path: $0) == key } })
    else { return nil }
    return path
  }

  func wikiMarkup(_ choice: QuickResult, from source: String, fragment: String?) -> String? {
    // Obsidian treats percent escapes in wikilinks as literal filename characters.
    let name = choice.path
    guard !name.contains(where: { "#[]|\\\r\n".contains($0) }) else { return nil }
    let suffix = fragment.map { "#" + $0 } ?? ""
    let label =
      choice.alias
      ?? ((choice.path as NSString).lastPathComponent as NSString).deletingPathExtension
    guard !(label + suffix).contains(where: { "[]|\\\r\n".contains($0) }) else { return nil }
    let markup: String
    if name.contains("%") {
      let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~/"))
      guard let destination = name.addingPercentEncoding(withAllowedCharacters: allowed) else {
        return nil
      }
      markup = "[" + label + "](</" + destination + suffix + ">)"
    } else {
      markup = "[[/" + name + suffix + "|" + label + "]]"
    }
    guard let link = noteLinks(source: markup).first, link.length == markup.utf16.count,
      target(link, from: source) == choice.path, link.fragment == fragment
    else { return nil }
    return markup
  }

  func mentions(of path: String) -> [String: String] {
    let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    let names = ([title] + (aliases[path] ?? [])).filter { !$0.isEmpty }
    guard !names.isEmpty, names.count <= 128 else { return [:] }
    let pattern = names.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
    guard
      let regex = try? NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{N}_])(?:" + pattern + ")(?![\\p{L}\\p{N}_])",
        options: .caseInsensitive)
    else { return [:] }
    var results = [String: String]()
    for candidate in paths where candidate != path {
      if Task.isCancelled { break }
      guard let body = text[candidate] else { continue }
      let range = NSRange(location: 0, length: body.utf16.count)
      guard regex.firstMatch(in: body, range: range) != nil else { continue }
      var ignored = IndexSet()
      for span in markdownSpans(source: body) {
        switch span.style {
        case .code, .comment, .metadata, .link:
          ignored.insert(integersIn: Int(span.start)..<Int(span.start + span.length))
        default: break
        }
      }
      for link in links[candidate] ?? [] {
        ignored.insert(integersIn: Int(link.start)..<Int(link.start + link.length))
      }
      regex.enumerateMatches(in: body, range: range) { match, _, stop in
        guard let hit = match?.range,
          !ignored.intersects(integersIn: hit.location..<NSMaxRange(hit)),
          let r = Range(hit, in: body)
        else { return }
        results[candidate] =
          String(body[..<r.lowerBound].suffix(36)) + String(body[r.lowerBound...].prefix(90))
        stop.pointee = true
      }
    }
    return results
  }
}

struct LinkRequest: Identifiable {
  let id = UUID()
  let source: String
  let range: NSRange
  let query: String
  let inserting: Bool
  var fragment: String? {
    let parts = query.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
    return parts.count == 2 && !parts[1].isEmpty ? String(parts[1]) : nil
  }

  func replacement(
    _ choice: VaultIndex.QuickResult, fragment: String?, index: VaultIndex, from path: String
  ) -> String? {
    guard let markup = index.wikiMarkup(choice, from: path, fragment: fragment),
      Range(range, in: source) != nil
    else { return nil }
    // Do not split an existing link or introduce an extra column in a pipe table.
    let raw = source as NSString
    let line = raw.substring(with: raw.lineRange(for: range))
    guard !line.contains("|") else { return nil }
    for link in noteLinks(source: source) {
      let existing = NSRange(location: Int(link.start), length: Int(link.length))
      if existing != range && existing.location < NSMaxRange(range)
        && NSMaxRange(existing) > range.location
      {
        return nil
      }
    }
    let updated = raw.replacingCharacters(in: range, with: markup)
    guard
      noteLinks(source: updated).contains(where: {
        $0.start == range.location && $0.length == markup.utf16.count
          && index.target($0, from: path) == choice.path
      })
    else { return nil }
    return markup
  }

  init(source: String, selection: NSRange, target: String? = nil) {
    self.source = source
    inserting = target == nil
    var range = selection
    var query = target ?? ""
    if target == nil, let r = Range(selection, in: source) {
      query = String(source[r])
      if r.isEmpty,
        let open = source[..<r.lowerBound].suffix(256).range(of: "[[", options: .backwards)
      {
        let input = source[open.upperBound..<r.lowerBound]
        if !input.contains(where: { $0.isNewline || "[]|".contains($0) }) {
          query = String(input)
          let tail = source[r.upperBound...]
          range = NSRange(
            open.lowerBound..<(tail.hasPrefix("]]") ? tail.dropFirst(2).startIndex : r.upperBound),
            in: source)
        }
      }
    }
    self.range = range
    self.query = query
  }
}

struct LinkBrowser: View {
  let index: VaultIndex
  let request: LinkRequest
  let choose: (VaultIndex.QuickResult, String?) -> Bool
  @State private var query = ""
  @State private var issue = false
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let parts = query.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
    let fragment = parts.count == 2 && !parts[1].isEmpty ? String(parts[1]) : nil
    let term = String((parts.first ?? "").drop(while: { $0 == "/" }))
    let matches = index.quickResults(term)
    NavigationStack {
      List {
        TextField("Name, alias or path#heading", text: $query).autocorrectionDisabled()
        if issue {
          Text("Cannot safely insert this link here. Check the note and try again in Source.")
            .foregroundStyle(.red)
        }
        if matches.isEmpty { Text("No matching notes. Use Quick switcher to create a note.") }
        ForEach(matches, id: \.path) { result in
          DisclosureGroup {
            if let body = index.text[result.path] {
              Text(verbatim: String(body.prefix(480))).font(.callout).textSelection(.enabled)
            }
            Button(request.inserting ? "Insert link" : "Open note") {
              if choose(result, fragment) { dismiss() } else { issue = true }
            }
          } label: {
            VStack(alignment: .leading) {
              Text(verbatim: result.path)
              if let alias = result.alias { Text(verbatim: alias).font(.caption) }
            }
          }
        }
      }.navigationTitle(request.inserting ? "Insert link" : "Preview links")
        .toolbar { Button("Cancel") { dismiss() } }
    }.onAppear { query = request.query }.frame(minWidth: 300, minHeight: 360)
  }
}

struct BrowseNotes: View {
  @ObservedObject var library: Library
  let mentions: Bool
  @State private var rows: [String: String]?
  @State private var filter = ""
  var body: some View {
    NavigationStack {
      List {
        if let rows {
          let keys = rows.keys.filter {
            filter.isEmpty || $0.localizedCaseInsensitiveContains(filter)
          }.sorted()
          if keys.isEmpty { Text("No matches") }
          ForEach(keys, id: \.self) { key in
            Button {
              library.action = nil
              if mentions { library.navigate(key) } else { library.search = "tag:" + key }
            } label: {
              VStack(alignment: .leading) {
                Text(verbatim: mentions ? key : "#" + key)
                Text(verbatim: rows[key] ?? "").font(.caption).foregroundStyle(.secondary)
                  .lineLimit(3)
              }
            }
          }
        } else {
          ProgressView()
        }
      }.searchable(text: $filter).navigationTitle(mentions ? "Unlinked mentions" : "Tags")
        .toolbar { Button("Done") { library.action = nil } }
    }.frame(minWidth: 300, minHeight: 360)
      .task(id: library.indexRevision) {
        let snapshot = library.index
        let path = library.selection ?? ""
        let worker = Task.detached { [mentions] in
          if mentions { return snapshot.mentions(of: path) }
          var counts = [String: Int]()
          for name in snapshot.documents {
            for tag in snapshot.noteTags(name) { counts[tag, default: 0] += 1 }
          }
          return counts.mapValues { "\($0) tagged" }
        }
        let result = await withTaskCancellationHandler {
          await worker.value
        } onCancel: {
          worker.cancel()
        }
        if !Task.isCancelled { rows = result }
      }
  }
}
