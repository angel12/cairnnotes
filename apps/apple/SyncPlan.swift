import Foundation

struct SyncPlan: Codable, Sendable {
  let parent: UUID?
  let target: UUID
  let local: [String: Data]
  let result: [SyncRevision]
  let changes: [String]
  let warnings: [String]
  // Only same-path content conflicts are swappable. A choice always keeps
  // both byte streams, including binary data, and preserves the original ID.
  var conflicts: [String: String]? = nil
  var localIDs: [String: UUID]? = nil
  // Only make() can certify that the installed bytes equal a stored snapshot.
  // A nil entry means this path did not exist locally before the download.
  private(set) var downloadOriginals: [String: Data?]? = nil

  func choosingLocal(_ paths: Set<String>) -> SyncPlan {
    guard let conflicts, !paths.isEmpty else { return self }
    var files = result
    var actions = changes
    for path in paths.sorted() {
      guard let copy = conflicts[path],
        let i = files.firstIndex(where: { $0.path == path }),
        let j = files.firstIndex(where: { $0.path == copy })
      else { continue }
      let remote = files[i]
      let recovered = files[j]
      files[i] = SyncRevision(fileID: remote.fileID, path: path, bytes: recovered.bytes)
      files[j] = SyncRevision(fileID: recovered.fileID, path: copy, bytes: remote.bytes)
      actions.removeAll { $0 == "Write locally · " + path }
      actions.append("Upload · " + path)
    }
    return SyncPlan(
      parent: parent, target: target, local: local, result: files,
      changes: actions, warnings: warnings, conflicts: conflicts, localIDs: localIDs)
  }

  var uploads: Bool { target != parent }
  var output: [String: Data] {
    Dictionary(uniqueKeysWithValues: result.map { ($0.path, $0.bytes) })
  }

  private static func recoveredName(_ path: String, used: inout Set<String>, local: [String: Data])
    -> String
  {
    let stem = (path as NSString).deletingPathExtension
    let ext = (path as NSString).pathExtension
    var n = 1
    while true {
      let name = stem + " recovered " + String(n) + (ext.isEmpty ? "" : "." + ext)
      if local[name] == nil && used.insert(linkKey(path: name)).inserted { return name }
      n += 1
    }
  }

  /// A pull-only plan that never started installing has no committed local
  /// effects. Reconcile it against the latest head instead of pinning a retry.
  func needsReplay(_ current: [String: Data]) -> Bool {
    if uploads { return true }
    let expected = output
    return Set(local.keys).union(expected.keys).contains {
      local[$0] != expected[$0] && current[$0] == expected[$0]
    }
  }

  /// Whether this journal is provably without effect, so the next sync can plan
  /// from the installed baseline as if the interrupted apply never ran.
  /// `committed` means the target snapshot is in the history just refreshed.
  /// - The baseline already names the target: only the journal removal was lost.
  /// - An upload whose snapshot was never committed: installation always follows
  ///   a successful publish, so no local byte changed. A reply lost after commit
  ///   is not this case: the refreshed history then contains the target. A request
  ///   still in flight can only commit against the old head, so it either fails
  ///   or becomes an ordinary remote revision for the next three-way merge.
  /// - A pull-only plan that never started installing (see `needsReplay`).
  func isRetired(applied: UUID?, committed: Bool, current: [String: Data]) -> Bool {
    if applied == target { return true }
    if uploads { return !committed }
    return !needsReplay(current)
  }

  /// Automatic sync removes at most this many files from the device in one pass.
  static let automaticRemovalLimit = 10

  /// Whether an automatic sync that would remove `removals` of the `total` files
  /// in scope must wait for review instead: more than ten files, or more than one
  /// in ten of the scope (always allowing one). A device publishing deletions
  /// while part of its folder was unavailable, or an empty snapshot, then cannot
  /// empty every other device into Trash unattended.
  static func exceedsAutomaticRemovalLimit(_ removals: Int, of total: Int) -> Bool {
    removals > min(automaticRemovalLimit, max(1, total / 10))
  }

  func moves(from prior: some Sequence<(UUID, String)>) -> [String: String] {
    let names = Dictionary(uniqueKeysWithValues: result.map { ($0.fileID, $0.path) })
    var moves: [String: String] = [:]
    for (id, path) in prior {
      if let next = names[id], path != next { moves[path] = next }
    }
    return moves
  }

  /// Renames this plan makes on this device. Unlike `moves`, this leaves out
  /// renames already made here, whose saved paths were updated at the time.
  var deviceMoves: [String: String] {
    moves(from: (localIDs ?? [:]).map { ($0.value, $0.key) })
  }

  /// Files this plan moves from the device to Trash. A move keeps its bytes at
  /// the new path and is not counted.
  func removals(moving moves: [String: String]) -> Int {
    let kept = output
    return local.keys.filter { kept[$0] == nil && moves[$0] == nil }.count
  }

  /// Whether this plan only completes `pending`: its recovery with nothing left to
  /// write locally and nothing to review. Applying it just records the baseline.
  func finishes(_ pending: SyncPlan) -> Bool {
    parent == pending.target && target == pending.target && local == output && warnings.isEmpty
  }

  func recovery(_ current: [String: Data]) -> SyncPlan {
    let expected = output
    var files = result
    var notes = warnings
    var used = Set(expected.keys.map { linkKey(path: $0) })
    for path in current.keys.sorted() {
      guard let bytes = current[path], bytes != local[path], bytes != expected[path] else {
        continue
      }
      let name: String
      if local[path] == nil && used.insert(linkKey(path: path)).inserted {
        // A new, unrelated file should never be moved to Trash.
        name = path
      } else {
        name = Self.recoveredName(path, used: &used, local: current)
        notes.append("External edit · preserve as " + name)
      }
      files.append(SyncRevision(fileID: UUID(), path: name, bytes: bytes))
    }
    let planned = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.bytes) })
    let paths = Set(current.keys).union(planned.keys).filter { current[$0] != planned[$0] }.sorted()
    return SyncPlan(
      parent: target, target: target, local: current, result: files,
      changes: ["Finish interrupted sync, then preview again"]
        + paths.map {
          (planned[$0] == nil ? "Move to local Trash · " : "Write locally · ") + $0
        }, warnings: notes, localIDs: localIDs)
  }

  /// Merge by stable identity first. Match external moves by unique unchanged
  /// content only. An ambiguous edit never replaces either writer's bytes.
  static func make(
    base: [SyncRevision], remote: [SyncRevision], local: [String: Data],
    parent: UUID?, deleteMissing: Bool, history: LiveHistory? = nil,
    trashed: Set<String> = [], moved: [String: String] = [:]
  ) throws -> SyncPlan {
    var remaining = local
    var localIDs: [String: UUID] = [:]
    var result: [SyncRevision] = []
    var warnings: [String] = []
    var used = Set<String>()
    let previous = Dictionary(uniqueKeysWithValues: base.map { ($0.fileID, $0) })
    let latest = Dictionary(uniqueKeysWithValues: remote.map { ($0.fileID, $0) })
    let originalNames = Set(base.map(\.path))
    let missing = Dictionary(grouping: base.filter { local[$0.path] == nil }, by: \.bytes)
    let candidates = Dictionary(
      grouping: local.filter { !originalNames.contains($0.key) }, by: \.value
    ).mapValues { $0.map(\.key) }
    var recovered: [(String, Data)] = []
    var conflicts: [String: String] = [:]
    var samePath = Set<String>()
    func add(_ file: SyncRevision) {
      if used.insert(linkKey(path: file.path)).inserted {
        result.append(file)
      } else {
        recovered.append((file.path, file.bytes))
      }
    }
    func recover(_ path: String, _ data: Data) { recovered.append((path, data)) }

    var droppedHistory = false
    for old in base {
      let other = latest[old.fileID]
      var path = old.path
      if remaining[path] == nil, let target = moved[path], remaining[target] != nil {
        path = target
      } else if !trashed.contains(path), remaining[path] == nil, missing[old.bytes]?.count == 1,
        let matches = candidates[old.bytes], matches.count == 1
      {
        path = matches[0]
      }
      guard let bytes = remaining.removeValue(forKey: path) else {
        if let other {
          if other.path != old.path, remaining[other.path] == other.bytes {
            localIDs[other.path] = old.fileID
            remaining.removeValue(forKey: other.path)
            add(other)
          } else if !deleteMissing && !trashed.contains(path) {
            add(other)
            warnings.append("Missing locally · restore " + other.path)
          } else if other.path != old.path || other.bytes != old.bytes {
            recover(other.path, other.bytes)
          }
        }
        continue
      }
      localIDs[path] = old.fileID
      guard let other else {
        if path != old.path || bytes != old.bytes { recover(path, bytes) }
        continue
      }
      let name = path == old.path ? other.path : path
      if path != old.path && other.path != old.path && other.path != path {
        add(other)
        recover(path, bytes)
        continue
      }
      // A co-editing state that does not match its file affects this note only:
      // drop it and merge the text as if coediting were off, then ask for review.
      var inconsistent = false
      if let history {
        do {
          if let file = try history.combine(old: old, remote: other, path: name, local: bytes) {
            add(file)
            continue
          }
        } catch {
          inconsistent = true
          droppedHistory = true
          warnings.append("Co-editing history does not match the file · merged as text · " + name)
        }
        // This note's co-editing history ends here. Live edits that only this
        // device's checkpoint holds would be lost with it, so keep them.
        if let unsaved = history.stranded(old: old, remote: other, local: bytes) {
          recover(path, unsaved)
        }
      }
      let merged: Data
      if bytes == other.bytes || other.bytes == old.bytes {
        merged = bytes
      } else if bytes == old.bytes {
        merged = other.bytes
      } else if name.lowercased().hasSuffix(".cairnink"),
        let drawing = mergeInk(base: old.bytes, local: bytes, remote: other.bytes)
      {
        merged = drawing
      } else if name.lowercased().hasSuffix(".md"),
        let a = String(data: old.bytes, encoding: .utf8),
        let b = String(data: bytes, encoding: .utf8),
        let c = String(data: other.bytes, encoding: .utf8),
        let text = mergeMarkdown(base: a, local: b, remote: c)
      {
        merged = Data(text.utf8)
      } else {
        merged = other.bytes
        if path == other.path { samePath.insert(path) }
        recover(path, bytes)
      }
      add(SyncRevision(fileID: old.fileID, path: name, bytes: merged,
        document: merged == other.bytes && !inconsistent ? other.document : nil))
    }
    for file in remote where previous[file.fileID] == nil {
      if remaining[file.path] != nil { localIDs[file.path] = file.fileID }
      if let data = remaining.removeValue(forKey: file.path), data != file.bytes {
        samePath.insert(file.path)
        recover(file.path, data)
      }
      add(file)
    }
    for (path, bytes) in remaining.sorted(by: { $0.key < $1.key }) {
      let id = UUID()
      localIDs[path] = id
      add(SyncRevision(fileID: id, path: path, bytes: bytes))
    }
    for (path, data) in recovered {
      let name = recoveredName(path, used: &used, local: local)
      result.append(SyncRevision(fileID: UUID(), path: name, bytes: data))
      if samePath.contains(path), local[path] == data { conflicts[path] = name }
      warnings.append("Conflict · keep both · " + name)
    }
    let output = Dictionary(uniqueKeysWithValues: result.map { ($0.path, $0.bytes) })
    let server = Dictionary(uniqueKeysWithValues: remote.map { ($0.path, $0.bytes) })
    let paths = Set(local.keys).union(server.keys).union(output.keys)
    var changes: [String] = []
    var originals: [String: Data?] = [:]
    for path in paths.sorted() {
      if server[path] != output[path] {
        changes.append((output[path] == nil ? "Delete on server · " : "Upload · ") + path)
      }
      if local[path] != output[path] {
        originals.updateValue(local[path], forKey: path)
        changes.append((output[path] == nil ? "Move to local Trash · " : "Write locally · ") + path)
      }
    }
    // Publish a new snapshot unless the server already matches its parent. Dropping
    // a co-editing state must be published even when the bytes agree, or the same
    // mismatch would send every later sync to review.
    let target: UUID
    if let parent, server == output, !droppedHistory {
      target = parent
    } else {
      target = UUID()
    }
    return SyncPlan(
      parent: parent, target: target, local: local, result: result,
      changes: changes, warnings: warnings, conflicts: conflicts.isEmpty ? nil : conflicts,
      localIDs: localIDs, downloadOriginals: target == parent ? originals : nil)
  }
}
