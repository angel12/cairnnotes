import Foundation
import os

extension NoteLink {
  var fragment: String? {
    target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
      .dropFirst().first.map(String.init)
  }
}

struct VaultNode: Identifiable {
  let id: String
  var children: [VaultNode]?
  var label: String {
    let name = (id as NSString).lastPathComponent
    return children == nil ? (name as NSString).deletingPathExtension : name
  }
}

struct VaultIndex {
  struct Stamp: Equatable {
    let modified: Date?
    let size: Int?
    let identity: Data?
  }

  private(set) var stamps: [String: Stamp] = [:]
  // Created locally since the last inventory. Never assume their contents
  // stayed unchanged until the first foreground check.
  private var additions = Set<String>()

  // Collect the initial baseline during the existing asset walk. Subsequent
  // foreground checks only read metadata, including identity for atomic swaps.
  static func inventory(_ root: URL) throws -> [String: Stamp] {
    let keys: [URLResourceKey] = [
      .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey,
      .fileResourceIdentifierKey,
    ]
    guard let items = FileManager.default.enumerator(
      at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles],
      errorHandler: { _, _ in true })
    else { throw NoteError.unavailable }
    var result = [String: Stamp]()
    let requested = Set(keys)
    for case let url as URL in items {
      if Task.isCancelled { throw CancellationError() }
      guard let flags = try? url.resourceValues(forKeys: requested),
        flags.isSymbolicLink != true else { continue }
      let relative = url.pathComponents.suffix(items.level).joined(separator: "/")
      if flags.isDirectory == true {
        result[relative + "/"] = Stamp(modified: nil, size: nil, identity: nil)
      } else {
        result[relative] = Stamp(modified: flags.contentModificationDate, size: flags.fileSize,
          identity: flags.fileResourceIdentifier as? Data)
      }
    }
    return result
  }

  enum Refresh {
    case unchanged, rebuild
    case notes(VaultIndex, contentChanged: Bool)
  }

  /// nil means the inventory requires a structural rebuild.
  func changedPaths(in current: [String: Stamp]) -> [String]? {
    // Swift string equality folds Unicode normalization. A byte-different
    // spelling still needs a new tree, even if the file stamp is identical.
    guard current.count == stamps.count + additions.count else { return nil }
    var changed: [String] = []
    for (path, stamp) in current {
      if let i = stamps.index(forKey: path) {
        guard stamps.keys[i].utf8.elementsEqual(path.utf8) else { return nil }
        if stamps.values[i] == stamp { continue }
      } else {
        guard let i = additions.firstIndex(of: path), additions[i].utf8.elementsEqual(path.utf8)
        else { return nil }
      }
      changed.append(path)
    }
    return changed
  }

  func changes(in disk: VaultDisk) throws -> Refresh {
    let current = try Self.inventory(disk.root)
    guard let changed = changedPaths(in: current) else { return .rebuild }
    guard !changed.isEmpty else { return .unchanged }
    // Apply the changed notes to the worker snapshot. The main actor only
    // publishes it if the vault and editor still match the starting revision.
    var updated = self
    updated.stamps = current
    updated.additions.removeAll()
    if !additions.isEmpty {
      // The visible inventory excludes Trash. Keep the list as fresh as the
      // structural rebuild this incremental update replaces.
      guard let entries = try? disk.trashed() else { return .rebuild }
      updated.trash = entries
    }
    var contentChanged = false
    for path in changed {
      // New folders and ordinary attachments have no indexed body. Read
      // newly created notes again to catch a racing external save.
      if additions.contains(path), !path.lowercased().hasSuffix(".md"), !Self.isInk(path) {
        // The first observed attachment could have changed since creation.
        if !path.hasSuffix("/") { contentChanged = true }
        continue
      }
      guard let before = text[path], let data = try? disk.file(path).read(),
        let after = String(data: data, encoding: .utf8) else { return .rebuild }
      if !before.utf8.elementsEqual(after.utf8) {
        updated.saved(path: path, body: after)
        contentChanged = true
      }
    }
    return .notes(updated, contentChanged: contentChanged)
  }

  // Keep Markdown-only operations (templates and prose editing) on paths.
  private(set) var completeNoteNames = false
  var paths: [String] = []
  private(set) var drawings: [String] = []
  private(set) var outdatedRecognition = Set<String>()
  private var markdownLabels: [String: [InkDocument.Box]] = [:]
  private var drawingDigests: [String: String] = [:]
  private var drawingDisk: VaultDisk?
  private var drawingText: [String: String] = [:]
  var documents: [String] { paths + drawings }

  func unavailableForIndexing(_ path: String) -> Bool {
    Self.isInk(path) ? drawingText[path] == nil : text[path] == nil
  }
  static func isInk(_ path: String) -> Bool { path.lowercased().hasSuffix(".cairnink") }
  /// ASCII punctuation, which a backslash escapes in a Markdown link destination.
  static let markdownPunctuation = CharacterSet(charactersIn: "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")
  static func icon(_ path: String) -> String { isInk(path) ? "pencil.and.scribble" : "doc.text" }

  static func readDrawing(_ file: NoteFile) throws -> (data: Data, text: String) {
    let data = try file.read(limit: 16 * 1024 * 1024)
    do {
      return (data, try inspectInk(data: data))
    } catch Failure.Invalid(let reason) {
      throw VaultIssue(reason)
    }
  }
  private var byName: [String: [String]] = [:]
  private var assetNames: [String: [String]] = [:]
  private(set) var aliases: [String: [String]] = [:]
  private var properties: [String: [String: [String]]] = [:]
  private var tags: [String: Set<String>] = [:]
  private var tasks: [String: Set<Bool>] = [:]
  // Include unresolved and ambiguous links. Adding a matching basename can
  // change their targets even though they have no backlinks yet.
  private var sourcesByName: [String: Set<String>] = [:]
  private var incoming: [String: Set<String>] = [:]
  private var outgoing: [String: Set<String>] = [:]
  var restored: [String] = []
  var folders: [String] = []
  var assets: [String] = []
  var text: [String: String] = [:]
  var links: [String: [NoteLink]] = [:]
  private(set) var sharedNoteNames: [[String]] = []
  var warnings: [String] = []
  var trash: [TrashEntry] = []
  var drafts: [Draft] = []
  var incompatibleDrawings: [String: String] = [:]
  var tree: [VaultNode] = []

  // Checkpoints are atomically replaced. Compare file identities so live sync
  // can catch new sessions without decoding drawings on the main actor.
  private var draftFiles: [String: UInt64] = [:]

  private static func checkpoints(_ disk: VaultDisk) throws -> [String: UInt64] {
    let fm = FileManager.default
    guard fm.fileExists(atPath: disk.recovery.path) else { return [:] }
    var files: [String: UInt64] = [:]
    for name in try fm.contentsOfDirectory(atPath: disk.recovery.path) where name.hasSuffix(".draft") {
      let attributes = try fm.attributesOfItem(atPath: disk.recovery.appending(path: name).path)
      guard let number = attributes[.systemFileNumber] as? NSNumber else { throw NoteError.unavailable }
      files[name] = number.uint64Value
    }
    return files
  }

  func draftsUnchanged(in root: URL) -> Bool {
    let disk = drawingDisk.flatMap { $0.root == root ? $0 : nil } ?? VaultDisk(root: root)
    guard let files = try? Self.checkpoints(disk) else { return false }
    return files.isEmpty || files == draftFiles
  }

  mutating func reconcileDrafts(_ disk: VaultDisk) {
    var snapshot = VaultIndex()
    _ = snapshot.readDrafts(disk, recoverDrafts: false)
    draftFiles = snapshot.draftFiles
    drafts = snapshot.drafts
  }

  private mutating func readDrafts(_ disk: VaultDisk, recoverDrafts: Bool) -> [String: String] {
    draftFiles = (try? Self.checkpoints(disk)) ?? [:]
    var unreadable: [String: String] = [:]
    for draft in disk.drafts(warnings: &warnings, unreadable: { unreadable[$0] = $1 }) {
      do {
        // Keep one visible draft per path in read-only indexes. During recovery,
        // reopen the newest session in place and save the rest as separate copies.
        let separate = drafts.contains { $0.path == draft.path }
        if !recoverDrafts && separate { continue }
        // Ink recovery only validates the draft, even on a read-only refresh.
        let path = recoverDrafts || Self.isInk(draft.path)
          ? try disk.recover(draft, separate: separate) : draft.path
        if recoverDrafts { restored.append(path) }
        guard path == draft.path else { continue }
        let ink = Self.isInk(path)
        let current = try? disk.file(path).read(limit: ink ? InkDocument.byteLimit : nil)
        if current == Data(draft.body.utf8) {
          // A read-only index must leave checkpoint cleanup to its owner.
          if recoverDrafts && ink { try disk.clear(resumed: draft) }
          if recoverDrafts && path.lowercased().hasSuffix(".canvas") {
            try disk.replaceCanvasDraft(path, expecting: draft, with: nil)
          }
        } else if ink && separate {
          // Saving a copy needs an explicit decision for drawings. Older drafts
          // stay on disk and are offered once the newest is resolved.
          continue
        } else if ink, let prior = draft.priorInkBase, let current,
          VaultDisk.digest(current) == prior
        {
          // Resolve against the actual file on every rebuild. Keep both digests
          // on disk so a subsequent file replacement is still recognizable.
          drafts.append(Draft(path: path, base: prior, body: draft.body, session: draft.session))
        } else {
          drafts.append(draft)
        }
      } catch {
        if Self.isInk(draft.path) {
          incompatibleDrawings[draft.path] = try? disk.draftDigest(
            draft.path, session: draft.session)
        }
        warnings.append("Draft retained for " + draft.path + " · " + error.localizedDescription)
      }
    }
    return unreadable
  }

  init() {}
  init(_ disk: VaultDisk, recoverDrafts: Bool = true, reusing prior: VaultIndex? = nil) throws {
    drawingDisk = disk
    if recoverDrafts { disk.finishMove(warnings: &warnings) }
    let unreadable = readDrafts(disk, recoverDrafts: recoverDrafts)
    // Take the baseline first so a file arriving during the scan triggers another pass.
    stamps = try Self.inventory(disk.root)
    let report = try scanReport(root: disk.root.path)
    completeNoteNames = report.warnings.isEmpty
    paths = report.paths
    warnings.append(contentsOf: report.warnings)
    byName = Dictionary(grouping: paths, by: Self.nameKey)
    sharedNoteNames = byName.keys.sorted().compactMap { key in
      guard let group = byName[key], group.count > 1 else { return nil }
      return group.sorted()
    }
    let known = Set(paths)
    for relative in stamps.keys.sorted() {
      if relative.hasSuffix("/") {
        folders.append(String(relative.dropLast()))
      } else if !known.contains(relative) {
        assets.append(relative)
      }
    }
    let pending = drafts.map(\.path).filter(Self.isInk)
    if !unreadable.isEmpty {
      for asset in assets where Self.isInk(asset) {
        if let digest = unreadable[VaultDisk.digest(Data(asset.utf8))] {
          incompatibleDrawings[asset] = digest
        }
      }
    }
    drawings = Set(assets.filter(Self.isInk)).union(pending).union(incompatibleDrawings.keys)
      .sorted()
    rebuildTree()
    assetNames = Dictionary(grouping: assets, by: Self.nameKey)
    // Bound simultaneous coordinated reads and keep warning order deterministic.
    // Workers only produce values. The caller owns all index mutations.
    let notes = paths
    let workers = notes.count < 128 ? 1 : min(4, ProcessInfo.processInfo.activeProcessorCount)
    for start in stride(from: 0, to: notes.count, by: 64) {
      try Task.checkCancellation()
      let end = min(start + 64, notes.count)
      let batch = OSAllocatedUnfairLock(initialState: [Int: (String, NoteIndex?)]())
      DispatchQueue.concurrentPerform(iterations: workers) { worker in
        for i in stride(from: start + worker, to: end, by: workers) {
          autoreleasepool {
            guard let bytes = try? disk.file(notes[i]).read(),
              let body = String(data: bytes, encoding: .utf8) else { return }
            // Reuse parsing only after a fresh read. Resolve links again
            // because a move or removal can change any target.
            let same = prior?.text[notes[i]]?.utf8.elementsEqual(bytes) == true
            let metadata = same ? nil : indexNote(source: body)
            batch.withLock { $0[i] = (body, metadata) }
          }
        }
      }
      let loaded = batch.withLock { $0 }
      for i in start..<end {
        if let (body, metadata) = loaded[i] {
          let path = notes[i]
          if let prior, metadata == nil, let parsed = prior.links[path] {
            text[path] = body
            tags[path] = prior.tags[path]
            aliases[path] = prior.aliases[path]
            properties[path] = prior.properties[path]
            tasks[path] = prior.tasks[path]
            recordLinks(parsed, path: path)
          } else {
            recordNote(path: path, body: body, metadata: metadata ?? indexNote(source: body))
          }
        } else {
          completeNoteNames = false
          warnings.append("Unavailable or non-UTF-8 note · " + notes[i])
        }
      }
    }
    for asset in assets where !Self.isImage(asset) && !Self.isAudio(asset) {
      if Self.isInk(asset) {
        do {
          let input = try Self.readDrawing(disk.file(asset))
          drawingText[asset] = input.text
          let boxes = InkDocument.markdownBoxes(input.data)
          if !boxes.isEmpty {
            markdownLabels[asset] = boxes
            let metadata = boxes.map { indexNote(source: $0.text) }
            tags[asset] = Set(metadata.flatMap(\.inlineTags).map { $0.lowercased() })
            recordLinks(metadata.flatMap(\.links), path: asset)
          }
          let digest = VaultDisk.digest(input.data)
          drawingDigests[asset] = digest
          if let recognized = try? String(contentsOf: disk.recognitionURL(digest), encoding: .utf8)
          {
            drawingText[asset, default: ""] += "\n" + recognized
            try? disk.trackRecognition(path: asset, digest: digest)
          } else if disk.hasOlderRecognition(path: asset, digest: digest) {
            outdatedRecognition.insert(asset)
          }
        } catch {
          warnings.append("Drawing unavailable · " + asset + " · " + error.localizedDescription)
        }
      } else {
        recordAssetWarning(asset)
      }
    }
    let plugins = disk.root.appending(path: ".obsidian/plugins")
    if FileManager.default.fileExists(atPath: plugins.path) {
      warnings.append("Obsidian plugins detected. Plugin code will not run.")
    }
    do { trash = try disk.trashed() } catch {
      warnings.append("Trash unavailable · " + error.localizedDescription)
    }
  }

  // Use the current buffer for playback without exposing stale navigation offsets.
  static func audioLinks(in body: String) -> [NoteLink] {
    guard body.contains("!") else { return [] }
    return noteLinks(source: body).filter { $0.embed && isAudio($0.target.components(separatedBy: "#")[0]) }
  }

  static func isAudio(_ path: String) -> Bool {
    path.lowercased().hasSuffix(".m4a")
  }

  static func isImage(_ path: String) -> Bool {
    ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff"].contains(
      (path as NSString).pathExtension.lowercased())
  }

  // Keep the legacy path-only filter tolerant while interactive queries explain incomplete syntax.
  func search(_ query: String) -> [String] { searchPage(query, partial: true).paths }

  func searchPage(
    _ input: String, limit: Int = .max, partial: Bool = false, excluding: [String] = []
  ) -> SearchPage {
    let query: NoteQuery
    do { query = try NoteQuery.parse(input, partial: partial) } catch {
      return SearchPage(issue: error.localizedDescription)
    }
    var page = SearchPage()
    let ignored = Set(excluding)
    for path in documents {
      if Task.isCancelled || page.paths.count >= limit { break }
      if !ignored.isEmpty {
        var item = path
        while !item.isEmpty && !ignored.contains(item) {
          item = (item as NSString).deletingLastPathComponent
        }
        if !item.isEmpty { continue }
      }
      let body = text[path] ?? drawingText[path] ?? ""
      var parsedTasks: [NoteTask]?
      let context = query.match(
        { key, value in
          let found: Bool
          switch key {
          case "links":
            return outgoing[path]?.sorted().first { $0.localizedCaseInsensitiveContains(value) }
          case "linkedby":
            return incoming[path]?.sorted().first { $0.localizedCaseInsensitiveContains(value) }
          case "is": found = (incoming[path] ?? []).isEmpty && (outgoing[path] ?? []).isEmpty
          case "file":
            found = (path as NSString).lastPathComponent.localizedCaseInsensitiveContains(value)
          case "path": found = path.localizedCaseInsensitiveContains(value)
          case "content": return body.excerpt(matching: value)
          case "tag":
            let tag = value.drop(while: { $0 == "#" }).lowercased()
            return tags[path]?.sorted().first { $0 == tag || $0.hasPrefix(tag + "/") }.map {
              "#" + $0
            }
          case "task" where ["open", "done"].contains(value.lowercased()):
            found = tasks[path]?.contains(value.lowercased() == "done") == true
          case "task", "task-todo", "task-done":
            guard tasks[path] != nil else { return nil }
            if parsedTasks == nil { parsedTasks = noteTasks(source: body) }
            for task in parsedTasks ?? []
            where key == "task" || task.checked == (key == "task-done") {
              let raw = body as NSString
              let line = raw.lineRange(for: NSRange(location: Int(task.marker), length: 0))
              let content = Int(task.marker) + 3
              let end = NSMaxRange(line)
              guard content <= end else { continue }
              let title = raw.substring(with: NSRange(location: content, length: end - content))
              if let excerpt = title.excerpt(matching: value) {
                return (task.checked ? "- [x] " : "- [ ] ")
                  + excerpt.trimmingCharacters(in: .whitespaces)
              }
          }
            return nil
          default:
            return path.localizedCaseInsensitiveContains(value) ? "" : body.excerpt(matching: value)
        }
          return found ? "" : nil
        },
        property: { name, value in
          for (key, values) in properties[path] ?? [:]
          where key.caseInsensitiveCompare(name) == .orderedSame {
            if value.isEmpty { return key }
            for item in values {
              if let excerpt = item.excerpt(matching: value) { return key + ": " + excerpt }
            }
          }
          return nil
        })
      if let context {
        page.paths.append(path)
        if !context.isEmpty { page.contexts[path] = String(context.prefix(180)) }
      }
    }
    return page
  }

  private static func frontmatterTags(_ body: String) -> [String] {
    guard body.hasPrefix("---\n") || body.hasPrefix("---\r\n") else { return [] }
    var tags: [String] = []
    var inList = false
    // Stop at the closing fence without allocating a substring for every body line.
    var remaining = body.dropFirst(4)
    while !remaining.isEmpty {
      let line = remaining.prefix(while: { !$0.isNewline })
      remaining = remaining[line.endIndex...].dropFirst()
      if line == "---" { return tags }
      let trimmed = line.drop(while: { $0.isWhitespace })
      if trimmed.isEmpty || trimmed.first == "#" { continue }
      let values: Substring
      if let colon = line.firstIndex(of: ":"),
        ["tags", "tag"].contains(line[..<colon].lowercased())
      {
        values = line[line.index(after: colon)...]
        inList = true
      } else if inList, trimmed.hasPrefix("- ") {
        values = trimmed.dropFirst()
      } else {
        inList = false
        continue
      }
      // A quoted "#tag" is a tag value. A hash after whitespace starts a comment.
      let end = values.firstMatch(of: #/(?:^|\s)#/#)?.range.lowerBound ?? values.endIndex
      for item in values[..<end].split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
        let name = item.trimmingCharacters(in: CharacterSet(charactersIn: "[]\"'")).drop(while: {
          $0 == "#"
        })
        if name.contains(where: { !$0.isNumber }) { tags.append(String(name)) }
      }
    }
    return []
  }

  private static func nameKey(_ path: String) -> String {
    linkKey(path: (path as NSString).lastPathComponent)
  }

  private mutating func rebuildTree() {
    let grouped = Dictionary(grouping: folders + documents) {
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
  }

  mutating func addAsset(_ path: String) {
    guard !assets.contains(path) else { return }
    let oldCount = folders.count
    addParents(of: path)
    if folders.count != oldCount { rebuildTree() }
    assets.append(path)
    additions.insert(path)
    assetNames[Self.nameKey(path), default: []].append(path)
    if !Self.isImage(path) && !Self.isAudio(path) {
      recordAssetWarning(path)
    }
    relink(sourcesByName[Self.nameKey(path)] ?? [])
  }

  private mutating func recordAssetWarning(_ path: String) {
    if path.lowercased().hasSuffix(".canvas") {
      warnings.append("Canvas · Review unsupported features before saving · " + path)
    } else {
      warnings.append("Preserved without editing · " + path)
    }
  }

  private static func referenceName(_ link: NoteLink) -> String? {
    let raw = link.target.components(separatedBy: "#")[0].trimmingCharacters(in: .whitespaces)
    return raw.isEmpty ? nil : nameKey(raw.removingPercentEncoding ?? raw)
  }

  func ambiguousNotes(_ link: NoteLink, from path: String) -> [String] {
    guard let name = Self.referenceName(link), !Self.isInk(name),
      let pool = byName[name.hasSuffix(".md") ? name : name + ".md"], pool.count > 1
    else { return [] }
    let matches = pool.filter { resolve(notes: [$0], source: path, link: link.target) != nil }
    return matches.count > 1 ? matches : []
  }

  func target(_ link: NoteLink, from path: String) -> String? {
    guard let name = Self.referenceName(link) else { return path }
    return target(link, named: name, from: path)
  }

  private func target(_ link: NoteLink, named name: String, from path: String) -> String? {
    if let candidates = assetNames[name],
      let asset = resolveAsset(paths: candidates, source: path, link: link.target)
    {
      return asset
    }
    // A missing or ambiguous drawing must never fall through to Name.cairnink.md.
    if Self.isInk(name) { return nil }
    let noteName = name.hasSuffix(".md") ? name : name + ".md"
    guard let candidates = byName[noteName] else { return nil }
    return resolve(notes: candidates, source: path, link: link.target)
  }

  mutating func saved(path: String, body: String) {
    recordNote(path: path, body: body, metadata: indexNote(source: body))
  }

  private mutating func recordNote(path: String, body: String, metadata: NoteIndex) {
    let parsed = metadata.links
    let names = Set((Self.frontmatterTags(body) + metadata.inlineTags).map { $0.lowercased() })
    var states = Set<Bool>()
    if metadata.hasDoneTasks { states.insert(true) }
    if metadata.hasOpenTasks { states.insert(false) }
    properties[path] = metadata.properties.isEmpty ? nil : metadata.properties
    aliases[path] = metadata.aliases.isEmpty ? nil : metadata.aliases
    tags[path] = names.isEmpty ? nil : names
    tasks[path] = states.isEmpty ? nil : states
    text[path] = body
    recordLinks(parsed, path: path)
  }

  private mutating func recordLinks(_ parsed: [NoteLink], path: String) {
    let previous = links.updateValue(parsed, forKey: path)
    var removed = Set(previous?.compactMap(Self.referenceName) ?? [])
    var targets = Set<String>()
    for link in parsed {
      guard let name = Self.referenceName(link) else { continue }
      if removed.remove(name) == nil { sourcesByName[name, default: []].insert(path) }
      if let dest = target(link, named: name, from: path), dest != path { targets.insert(dest) }
    }
    for name in removed {
      sourcesByName[name]?.remove(path)
      if sourcesByName[name]?.isEmpty == true { sourcesByName[name] = nil }
    }
    updateTargets(targets, path: path)
  }

  private mutating func updateTargets(_ targets: Set<String>, path: String) {
    let old = outgoing[path] ?? []
    for dest in old.subtracting(targets) { incoming[dest]?.remove(path) }
    for dest in targets.subtracting(old) { incoming[dest, default: []].insert(path) }
    outgoing[path] = targets
  }

  func hasTasks(_ path: String) -> Bool { tasks[path] != nil }

  func noteTags(_ path: String) -> [String] { tags[path]?.sorted() ?? [] }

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

  // These sources are outside the inline Markdown rewrite contract. Surface
  // them in the preview, including relative references inside the moving note.
  func manualReferences(from: String) -> [String] {
    var warnings = [String]()
    let leaf = (from as NSString).lastPathComponent
    let stem = (leaf as NSString).deletingPathExtension
    for path in paths {
      guard let body = text[path] else {
        warnings.append(path + " · unavailable for review")
        continue
      }
      let decoded = body.replacingOccurrences(of: "\\", with: "")
      guard path == from || decoded.localizedCaseInsensitiveContains(stem) || body.contains("%")
      else { continue }
      var header = false
      for (i, line) in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .enumerated()
      {
        if i == 0, line == "---" { header = true; continue }
        if header, line == "---" || line == "..." { header = false; continue }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        // A definition may follow a quote/list marker and put its URL on the next line.
        let definition = trimmed.contains("]:")
        guard definition || (header && (trimmed.contains("[") || trimmed.contains("]("))) else {
          continue
        }
        if path == from || (definition && trimmed.hasSuffix("]:"))
          || trimmed.replacingOccurrences(of: "\\", with: "").localizedCaseInsensitiveContains(stem)
          || trimmed.contains("%")
        {
          warnings.append(
            "\(path) · line \(i+1) · " + (header ? "property link" : "reference definition"))
        }
      }
    }
    for path in assets where path.lowercased().hasSuffix(".canvas") {
      guard let disk = drawingDisk, let data = try? disk.file(path).read(limit: 16 * 1024 * 1024),
        let source = String(data: data, encoding: .utf8), let canvas = try? inspectCanvas(source: source)
      else {
        warnings.append(path + " · Canvas unavailable for review")
        continue
      }
      for card in canvas.cards where card.kind == "file" {
        if linkKey(path: card.caption) == linkKey(path: from)
          || linkKey(path: (card.caption as NSString).lastPathComponent) == linkKey(path: leaf)
        {
          warnings.append(path + " · Canvas file card " + card.id + " · " + card.caption)
        }
      }
    }
    return warnings
  }

  func plan(from: String, to: String) throws -> MovePlan {
    let ink = Self.isInk(from)
    let destinationKey = linkKey(path: to)
    guard
      ink
        ? drawingDigests[from] != nil && Self.isInk(to)
        : text[from] != nil && to.lowercased().hasSuffix(".md"),
      !(paths + assets + folders).contains(where: { linkKey(path: $0) == destinationKey })
    else { throw VaultIssue("Choose an unused destination with the same file type.") }
    var after = self
    if ink {
      after.assetNames[Self.nameKey(from)]?.removeAll { $0 == from }
      after.assetNames[Self.nameKey(to), default: []].append(to)
    } else {
      after.byName[Self.nameKey(from)]?.removeAll { $0 == from }
      after.byName[Self.nameKey(to), default: []].append(to)
    }
    var changes: [MovePlan.Change] = []
    func rewrite(_ original: String, source: String, parsed: [NoteLink]) throws -> String {
      let updated = NSMutableString(string: original)
      // Rewrite back to front. Refuse rather than corrupt the note if ranges overlap.
      var located: [(link: NoteLink, range: NSRange)] = []
      for link in parsed.sorted(by: { $0.destination < $1.destination }) {
        guard let start = Int(exactly: link.destination),
          let length = Int(exactly: link.destinationLength),
          start >= (located.last.map { NSMaxRange($0.range) } ?? 0),
          length <= updated.length - start
        else { throw VaultIssue("Cannot safely rewrite the links in " + source) }
        located.append((link, NSRange(location: start, length: length)))
      }
      for (link, range) in located.reversed() {
        guard let resolved = target(link, from: source) else { continue }
        // Moving a namesake nearby can also redirect a previously unique wikilink.
        guard
          resolved == from || source == from
            || Self.nameKey(resolved) == Self.nameKey(to)
        else { continue }
        let dest = resolved == from ? to : resolved
        let nextSource = source == from ? to : source
        let pieces = link.target.split(
          separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let raw = pieces.first, !raw.isEmpty else { continue }
        var suffix = pieces.count > 1 ? "#" + pieces[1] : ""
        if updated.substring(with: range) != link.target {
          // The target has Markdown escapes and entities decoded, so escape the heading again.
          suffix = suffix.unicodeScalars.map { scalar in
            if scalar.properties.isWhitespace || scalar.value < 0x20 || scalar.value == 0x7F {
              return String(scalar).addingPercentEncoding(withAllowedCharacters: .alphanumerics)
                ?? ""
            }
            return Self.markdownPunctuation.contains(scalar) && scalar != "#"
              ? "\\" + String(scalar) : String(scalar)
          }.joined()
        }
        let isDrawing = Self.isInk(dest)
        let touchesDrawing = isDrawing || Self.isInk(source)
        let rooted = touchesDrawing && raw.hasPrefix("/")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~/"))
        var name = rooted ? "/" + dest : relative(dest, from: nextSource)
        if link.wiki || (source != from && resolved != from) {
          if after.target(link, from: nextSource) == dest { continue }
        }
        if link.wiki && !rooted {
          name = after.shortest(
            dest, from: nextSource, includeExtension: raw.lowercased().hasSuffix(".md"))
          // Escape syntax without converting readable Unicode into URL bytes.
          if touchesDrawing || name.contains(where: { "#[]|".contains($0) })
            || (name.removingPercentEncoding ?? name) != name {
            name = name.replacingOccurrences(of: "%", with: "%25")
          }
          name = name.replacingOccurrences(of: "#", with: "%23")
            .replacingOccurrences(of: "[", with: "%5B")
            .replacingOccurrences(of: "]", with: "%5D")
            .replacingOccurrences(of: "|", with: "%7C")
        } else {
          name = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        }
        var check = link
        check.target = name + suffix
        if after.target(check, from: nextSource) != dest {
          // A same-folder candidate can shadow even a unique vault suffix.
          name = "/" + (dest.addingPercentEncoding(withAllowedCharacters: allowed) ?? dest)
          check.target = name + suffix
          guard after.target(check, from: nextSource) == dest else {
            throw VaultIssue("Cannot safely rewrite the link in " + source)
          }
        }
        updated.replaceCharacters(in: range, with: name + suffix)
      }
      return updated as String
    }
    for source in paths {
      guard let original = text[source] else { continue }
      let updated = try rewrite(original, source: source, parsed: links[source] ?? [])
      if !original.utf8.elementsEqual(updated.utf8) {
        changes.append(.init(path: source, before: Data(original.utf8), after: Data(updated.utf8)))
      }
    }
    for source in drawings where links[source]?.isEmpty == false {
      guard
        source == from
          || (outgoing[source] ?? []).contains(where: {
            $0 == from || Self.nameKey($0) == Self.nameKey(to)
          })
      else { continue }
      var replacements: [String: String] = [:]
      for box in markdownLabels[source] ?? [] {
        let new = try rewrite(box.text, source: source, parsed: noteLinks(source: box.text))
        if !new.utf8.elementsEqual(box.text.utf8) { replacements[box.id] = new }
      }
      guard !replacements.isEmpty else { continue }
      guard let drawingDisk else { throw NoteError.unavailable }
      let before = try drawingDisk.file(source).read(limit: InkDocument.byteLimit)
      guard VaultDisk.digest(before) == drawingDigests[source] else { throw NoteError.changed }
      let updated = try rewriteInkLabels(data: before, replacements: replacements)
      changes.append(.init(path: source, before: before, after: updated))
    }
    let affected = Set([from, to] + changes.map(\.path))
    guard !drafts.contains(where: { affected.contains($0.path) }) else {
      throw VaultIssue("Save or discard affected drafts before moving this note.")
    }
    return MovePlan(from: from, to: to, changes: changes, drawingDigest: drawingDigests[from])
  }
}

// Incremental updates for structural actions whose effect on the index is
// fully known (#125). Each must leave the index equal to a full rebuild;
// `matchesRebuild` lets tests compare the two.
extension VaultIndex {
  /// A new Markdown note can affect both explicit and extensionless links.
  mutating func addNote(_ path: String, body: String) {
    let name = Self.nameKey(path)
    if byName[name]?.contains(path) != true {
      // Match the Rust scan's byte-wise sort.
      let at = Self.insertionIndex(in: paths) { $0.utf8.lexicographicallyPrecedes(path.utf8) }
      paths.insert(path, at: at)
      additions.insert(path)
      byName[name, default: []].append(path)
      if byName[name, default: []].count > 1 {
        byName[name]?.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        sharedNoteNames = byName.keys.sorted().compactMap { key in
          guard let group = byName[key], group.count > 1 else { return nil }
          return group.sorted()
        }
      }
      addParents(of: path)
      if !Self.insertNode(path, folder: false, into: &tree) { rebuildTree() }
    }
    var affected = sourcesByName[name] ?? []
    if name.hasSuffix(".md") { affected.formUnion(sourcesByName[String(name.dropLast(3))] ?? []) }
    relink(affected)
    saved(path: path, body: body)
  }

  /// A folder created on disk since this index was built.
  mutating func addFolder(_ path: String) {
    guard !folders.contains(path) else { return }
    folders.append(path)
    additions.insert(path + "/")
    addParents(of: path)
    if !Self.insertNode(path, folder: true, into: &tree) { rebuildTree() }
  }

  private static func insertionIndex<T>(in items: [T], before: (T) -> Bool) -> Int {
    var low = 0
    var high = items.count
    while low < high {
      let mid = (low + high) / 2
      if before(items[mid]) { low = mid + 1 } else { high = mid }
    }
    return low
  }

  // Only copy the sidebar branch that changed. A new ancestor or a locale
  // sort tie needs the full builder to reproduce its stable ordering.
  private static func insertNode(_ path: String, folder: Bool, into nodes: inout [VaultNode]) -> Bool {
    func insert(_ nodes: inout [VaultNode], parent: String, parts: ArraySlice<Substring>) -> Bool {
      if let next = parts.first {
        let id = parent.isEmpty ? String(next) : parent + "/" + next
        guard let i = nodes.firstIndex(where: { $0.id == id && $0.children != nil }),
          var children = nodes[i].children
        else { return false }
        guard insert(&children, parent: id, parts: parts.dropFirst()) else { return false }
        nodes[i].children = children
        return true
      }
      let at = insertionIndex(in: nodes) { node in
        if (node.children != nil) != folder { return node.children != nil }
        return node.id.localizedStandardCompare(path) == .orderedAscending
      }
      if at < nodes.count, nodes[at].id.localizedStandardCompare(path) == .orderedSame { return false }
      nodes.insert(VaultNode(id: path, children: folder ? [] : nil), at: at)
      return true
    }
    return insert(&nodes, parent: "", parts: path.split(separator: "/").dropLast())
  }

  private mutating func addParents(of path: String) {
    var folder = (path as NSString).deletingLastPathComponent
    while !folder.isEmpty && folder != "/" {
      if !folders.contains(folder) {
        folders.append(folder)
        additions.insert(folder + "/")
      }
      folder = (folder as NSString).deletingLastPathComponent
    }
  }

  /// True when every component of `path` is stored on disk with exactly this
  /// spelling. A case- or normalization-insensitive volume can put "notes/A.md"
  /// inside an existing "Notes" folder; a rebuild would list the stored name.
  static func storedExactly(_ path: String, root: URL) -> Bool {
    storedPath(path, root: root)?.utf8.elementsEqual(path.utf8) == true
  }

  static func storedPath(_ path: String, root: URL) -> String? {
    var parent = root
    var stored: [String] = []
    for name in path.split(separator: "/", omittingEmptySubsequences: false).map(String.init) {
      guard let entries = try? FileManager.default.contentsOfDirectory(atPath: parent.path)
      else { return nil }
      if entries.contains(where: { $0.utf8.elementsEqual(name.utf8) }) {
        stored.append(name)
      } else {
        // Ask the volume for the spelling. A folded string match alone could
        // select another directory on a case-sensitive volume.
        guard let actual = try? parent.appending(path: name).resourceValues(forKeys: [.nameKey]).name,
          entries.contains(where: { $0.utf8.elementsEqual(actual.utf8) })
        else { return nil }
        stored.append(actual)
      }
      parent.append(path: name)
    }
    return stored.joined(separator: "/")
  }

  private mutating func relink(_ sources: Set<String>) {
    for path in sources {
      let targets = (links[path] ?? []).compactMap { target($0, from: path) }
      updateTargets(Set(targets).subtracting([path]), path: path)
    }
  }

  /// Compares everything a rebuild derives from disk. Enumeration order of
  /// folders and assets and empty link sets carry no meaning.
  func matchesRebuild(_ other: VaultIndex) -> [String] {
    func sets(_ value: [String: Set<String>]) -> [String: Set<String>] { value.filter { !$0.value.isEmpty } }
    func sorted(_ value: [String: [String]]) -> [String: [String]] {
      value.filter { !$0.value.isEmpty }.mapValues { $0.sorted() }
    }
    func shape(_ nodes: [VaultNode]) -> [String] {
      nodes.flatMap { [$0.id + ($0.children == nil ? "" : "/")] + shape($0.children ?? []) }
    }
    var differences: [String] = []
    func check(_ name: String, _ same: Bool) { if !same { differences.append(name) } }
    // String equality ignores Unicode normalization; stored names do not.
    func bytes(_ list: [String]) -> [[UInt8]] { list.map { Array($0.utf8) } }
    check("paths", bytes(paths) == bytes(other.paths))
    check("drawings", bytes(drawings) == bytes(other.drawings))
    check("folders", Set(bytes(folders)) == Set(bytes(other.folders)))
    check("assets", Set(bytes(assets)) == Set(bytes(other.assets)))
    check("text", text == other.text)
    check("links", links.mapValues { $0.map(\.target) } == other.links.mapValues { $0.map(\.target) })
    check("tags", tags == other.tags)
    check("properties", properties == other.properties)
    check("aliases", aliases == other.aliases)
    check("tasks", tasks == other.tasks)
    check("sourcesByName", sourcesByName == other.sourcesByName)
    check("incoming", sets(incoming) == sets(other.incoming))
    check("outgoing", sets(outgoing) == sets(other.outgoing))
    check("byName", sorted(byName) == sorted(other.byName))
    check("assetNames", sorted(assetNames) == sorted(other.assetNames))
    check("sharedNoteNames", sharedNoteNames == other.sharedNoteNames)
    check("tree", shape(tree) == shape(other.tree))
    check("drafts", drafts.map(\.path) == other.drafts.map(\.path))
    check("trash", trash.map(\.path) == other.trash.map(\.path))
    check("warnings", warnings.sorted() == other.warnings.sorted())
    check("drawingText", drawingText == other.drawingText)
    check("drawingDigests", drawingDigests == other.drawingDigests)
    return differences
  }
}
