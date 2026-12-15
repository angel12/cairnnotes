import Foundation

struct VaultNode: Identifiable {
  let id: String
  var children: [VaultNode]?
  var label: String {
    let name = (id as NSString).lastPathComponent
    return children == nil ? (name as NSString).deletingPathExtension : name
  }
}

struct VaultIndex {
  var paths: [String] = []
  private var byName: [String: [String]] = [:]
  private var assetNames: [String: [String]] = [:]
  private var incoming: [String: Set<String>] = [:]
  private var outgoing: [String: Set<String>] = [:]
  var restored: [String] = []
  var folders: [String] = []
  var assets: [String] = []
  var text: [String: String] = [:]
  var links: [String: [NoteLink]] = [:]
  var warnings: [String] = []
  var trash: [TrashEntry] = []
  var drafts: [Draft] = []
  var tree: [VaultNode] = []

  init() {}
  init(_ disk: VaultDisk) throws {
    disk.finishMove(warnings: &warnings)
    for draft in disk.drafts(warnings: &warnings) {
      do {
        let path = try disk.recover(draft)
        restored.append(path)
        if path == draft.path && (try? disk.file(path).read()) != Data(draft.body.utf8) {
          drafts.append(draft)
        }
      } catch {
        warnings.append("Draft retained for " + draft.path + " · " + error.localizedDescription)
      }
    }
    let fm = FileManager.default
    let report = try scanReport(root: disk.root.path)
    paths = report.paths
    warnings.append(contentsOf: report.warnings)
    byName = Dictionary(grouping: paths, by: Self.nameKey)
    let known = Set(paths)
    if let items = fm.enumerator(
      at: disk.root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
      options: [.skipsHiddenFiles], errorHandler: { _, _ in true })
    {
      for case let url as URL in items {
        let relative = url.pathComponents.dropFirst(disk.root.pathComponents.count).joined(
          separator: "/")
        guard let flags = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
          flags.isSymbolicLink != true
        else { continue }
        if flags.isDirectory == true {
          folders.append(relative)
        } else if !known.contains(relative) {
          assets.append(relative)
        }
      }
    }
    let grouped = Dictionary(grouping: folders + paths) {
      ($0 as NSString).deletingLastPathComponent
    }
    let dirs = Set(folders)
    func nodes(_ parent: String) -> [VaultNode] {
      (grouped[parent] ?? []).sorted {
        if dirs.contains($0) != dirs.contains($1) { return dirs.contains($0) }
        return $0.localizedStandardCompare($1) == .orderedAscending
      }.map { VaultNode(id: $0, children: dirs.contains($0) ? nodes($0) : nil) }
    }
    tree = nodes("")
    assetNames = Dictionary(grouping: assets, by: Self.nameKey)
    for path in paths {
      guard let bytes = try? disk.file(path).read(), let body = String(data: bytes, encoding: .utf8)
      else {
        warnings.append("Unavailable or non-UTF-8 note · " + path)
        continue
      }
      saved(path: path, body: body)
    }
    for group in byName.values where group.count > 1 {
      warnings.append("Duplicate name · " + group.joined(separator: ", "))
    }
    for asset in assets where !Self.isImage(asset) {
      warnings.append("Preserved without editing · " + asset)
    }
    let plugins = disk.root.appending(path: ".obsidian/plugins")
    if fm.fileExists(atPath: plugins.path) {
      warnings.append("Obsidian plugins detected. Plugin code will not run.")
    }
    do { trash = try disk.trashed() } catch {
      warnings.append("Trash unavailable · " + error.localizedDescription)
    }
  }

  static func isImage(_ path: String) -> Bool {
    ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff"].contains(
      (path as NSString).pathExtension.lowercased())
  }

  func search(_ query: String) -> [String] {
    paths.filter {
      $0.localizedCaseInsensitiveContains(query)
        || text[$0]?.localizedCaseInsensitiveContains(query) == true
    }
  }

  private static func nameKey(_ path: String) -> String {
    linkKey(path: (path as NSString).lastPathComponent)
  }

  mutating func addAsset(_ path: String) {
    assets.append(path)
    assetNames[Self.nameKey(path), default: []].append(path)
  }

  func target(_ link: NoteLink, from path: String) -> String? {
    let raw = link.target.components(separatedBy: "#")[0].trimmingCharacters(in: .whitespaces)
    if raw.isEmpty { return path }
    var name = Self.nameKey(raw.removingPercentEncoding ?? raw)
    if let candidates = assetNames[name],
      let asset = resolveAsset(paths: candidates, source: path, link: link.target)
    {
      return asset
    }
    if !name.hasSuffix(".md") { name += ".md" }
    guard let candidates = byName[name] else { return nil }
    return resolve(notes: candidates, source: path, link: link.target)
  }

  mutating func saved(path: String, body: String) {
    let parsed = noteLinks(source: body)
    text[path] = body
    links[path] = parsed
    let targets = Set(parsed.compactMap { target($0, from: path) }).subtracting([path])
    let old = outgoing[path] ?? []
    for dest in old.subtracting(targets) { incoming[dest]?.remove(path) }
    for dest in targets.subtracting(old) { incoming[dest, default: []].insert(path) }
    outgoing[path] = targets
  }

  func backlinks(_ path: String) -> [String] {
    incoming[path]?.sorted() ?? []
  }

  private func shortest(_ dest: String, from source: String, includeExtension: Bool) -> String {
    let key = Self.nameKey(dest)
    let candidates = byName[key] ?? assetNames[key] ?? []
    let parts = dest.split(separator: "/")
    for count in 1...parts.count {
      let suffix = parts.suffix(count).joined(separator: "/")
      let folded = linkKey(path: suffix)
      let matches = candidates.filter { path in
        let value = linkKey(path: path)
        return value == folded || value.hasSuffix("/" + folded)
      }
      guard matches.count == 1 else { continue }
      return !includeExtension && key.hasSuffix(".md") ? String(suffix.dropLast(3)) : suffix
    }
    return relative(dest, from: source)
  }

  private func relative(_ target: String, from path: String) -> String {
    var base = Array(path.split(separator: "/").dropLast())
    var parts = target.split(separator: "/")
    while let first = base.first, first == parts.first {
      base.removeFirst()
      parts.removeFirst()
    }
    return String(repeating: "../", count: base.count) + parts.joined(separator: "/")
  }

  func plan(from: String, to: String) throws -> MovePlan {
    guard paths.contains(from), text[from] != nil, !paths.contains(to), from != to else {
      throw VaultIssue("Choose an unused destination for this note.")
    }
    var after = self
    after.byName[Self.nameKey(from)]?.removeAll { $0 == from }
    after.byName[Self.nameKey(to), default: []].append(to)
    var changes: [MovePlan.Change] = []
    for source in paths {
      guard let original = text[source] else { continue }
      let updated = NSMutableString(string: original)
      for link in (links[source] ?? []).reversed() {
        guard let resolved = target(link, from: source) else { continue }
        // Moving a namesake nearby can also redirect a previously unique wikilink.
        guard
          resolved == from || source == from
            || (link.wiki && Self.nameKey(resolved) == Self.nameKey(to))
        else { continue }
        let dest = resolved == from ? to : resolved
        let nextSource = source == from ? to : source
        let pieces = link.target.split(
          separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let raw = pieces.first, !raw.isEmpty else { continue }
        let suffix = pieces.count > 1 ? "#" + pieces[1] : ""
        var name = relative(dest, from: nextSource)
        if link.wiki {
          if after.target(link, from: nextSource) == dest { continue }
          name = after.shortest(
            dest, from: nextSource, includeExtension: raw.lowercased().hasSuffix(".md"))
        } else {
          name =
            name.addingPercentEncoding(
              withAllowedCharacters: CharacterSet.alphanumerics.union(
                CharacterSet(charactersIn: "-._~/"))) ?? name
        }
        updated.replaceCharacters(
          in: NSRange(location: Int(link.destination), length: Int(link.destinationLength)),
          with: name + suffix)
      }
      let before = Data(original.utf8)
      let after = Data((updated as String).utf8)
      if before != after { changes.append(.init(path: source, before: before, after: after)) }
    }
    return MovePlan(from: from, to: to, changes: changes)
  }
}
