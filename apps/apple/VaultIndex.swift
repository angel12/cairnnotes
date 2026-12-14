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
    try disk.finishMove()
    let fm = FileManager.default
    paths = try scan(root: disk.root.path)
    byName = Dictionary(grouping: paths, by: { ($0 as NSString).lastPathComponent })
    let known = Set(paths)
    if let items = fm.enumerator(
      at: disk.root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
      options: [.skipsHiddenFiles])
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
    for path in paths {
      guard let bytes = try? disk.file(path).read(), let body = String(data: bytes, encoding: .utf8)
      else {
        warnings.append("Unavailable or non-UTF-8 note · " + path)
        continue
      }
      text[path] = body
      links[path] = noteLinks(source: body)
    }
    for group in Dictionary(
      grouping: paths, by: { ($0 as NSString).lastPathComponent.lowercased() }
    ).values where group.count > 1 {
      warnings.append("Duplicate name · " + group.joined(separator: ", "))
    }
    for asset in assets where !Self.isImage(asset) {
      warnings.append("Preserved without editing · " + asset)
    }
    let plugins = disk.root.appending(path: ".obsidian/plugins")
    if fm.fileExists(atPath: plugins.path) {
      warnings.append("Obsidian plugins detected. Plugin code will not run.")
    }
    trash = try disk.trashed()
    drafts = try disk.drafts()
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

  func target(_ link: NoteLink, from path: String) -> String? {
    let destination = link.target.components(separatedBy: "#")[0]
    if link.embed && Self.isImage(destination) {
      let decoded = destination.removingPercentEncoding ?? destination
      let base = URL(fileURLWithPath: "/").appending(path: path).deletingLastPathComponent()
      let local = base.appending(path: decoded).standardizedFileURL.pathComponents.dropFirst()
        .joined(separator: "/")
      if assets.contains(local) { return local }
      if assets.contains(decoded) { return decoded }
      let candidates = assets.filter { $0.hasSuffix("/" + decoded) }
      return candidates.count == 1 ? candidates.first : nil
    }
    if destination.isEmpty { return path }
    var name = ((destination.removingPercentEncoding ?? destination) as NSString).lastPathComponent
    if !name.lowercased().hasSuffix(".md") { name += ".md" }
    guard let candidates = byName[name] else { return nil }
    return resolve(notes: candidates, source: path, link: link.target)
  }

  func backlinks(_ path: String) -> [String] {
    paths.filter { source in
      source != path && links[source]?.contains(where: { target($0, from: source) == path }) == true
    }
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
    var changes: [MovePlan.Change] = []
    for source in paths {
      guard let original = text[source] else { continue }
      let updated = NSMutableString(string: original)
      for link in (links[source] ?? []).reversed() {
        guard let resolved = target(link, from: source), resolved == from || source == from else {
          continue
        }
        let dest = resolved == from ? to : resolved
        let nextSource = source == from ? to : source
        let pieces = link.target.split(
          separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let raw = pieces.first, !raw.isEmpty else { continue }
        let suffix = pieces.count > 1 ? "#" + pieces[1] : ""
        var name = relative(dest, from: nextSource)
        if link.wiki {
          name = dest
          if !raw.lowercased().hasSuffix(".md") && name.lowercased().hasSuffix(".md") {
            name = String(name.dropLast(3))
          }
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
