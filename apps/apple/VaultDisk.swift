import Combine
import CryptoKit
import Darwin
import Foundation
import os

struct VaultIssue: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

struct TrashEntry: Identifiable {
  var removed: Date? = nil
  let id: String
  let path: String
}

struct Draft: Codable, Equatable {
  let path: String
  let base: String
  let body: String
  /// The editor session that wrote this draft. Each session owns its own
  /// file, so one window's save cannot remove another window's kept draft.
  /// Nil for drafts written before sessions existed.
  var session: String? = nil
  // During a collaborative file swap the checkpoint can outlive either side.
  var priorInkBase: String? = nil
}

struct MovePlan: Codable, Identifiable {
  struct Change: Codable {
    let path: String
    let before: Data
    let after: Data

    var linkPreview: [String] {
      func parsed(_ bytes: Data) -> [NoteLink] {
        if path.lowercased().hasSuffix(".cairnink") {
          return InkDocument.markdownSources(bytes).flatMap { noteLinks(source: $0) }
        }
        return noteLinks(source: String(decoding: bytes, as: UTF8.self))
      }
      let old = parsed(before)
      let new = parsed(after)
      return zip(old, new).compactMap { a, b in
        a.target == b.target ? nil : a.target + " → " + b.target
      }
    }
  }
  var id: String { from }
  let from: String
  let to: String
  let changes: [Change]
  var drawingDigest: String?
}

/// Disk mutations are scoped to visible relative paths. Only our trash has a hidden prefix.
struct VaultDisk: Sendable {
  let root: URL
  private var fm: FileManager { .default }
  static func digest(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }
  /// Per-vault application state (agents, recognition, settings keys), keyed by path.
  let state: URL
  /// Drafts and the move journal. Keyed by the folder's identity, so they
  /// follow a renamed or moved vault and never surface in a different folder
  /// mounted at the same path. Falls back to `state` when the volume cannot
  /// identify the folder.
  let recovery: URL
  init(root: URL, recoveryRoot: URL = URL.applicationSupportDirectory.appending(path: "Recovery")) {
    self.root = root
    state = recoveryRoot.appending(
      path: Self.digest(Data(root.standardizedFileURL.path.utf8)))
    recovery =
      Self.folderIdentity(root).map {
        recoveryRoot.appending(path: "Folders").appending(path: $0)
      } ?? state
  }

  /// Volume UUID, inode and birth time of the vault folder, as `SyncIdentity`
  /// uses for sync state. Nil when the volume cannot supply all three.
  static func folderIdentity(_ root: URL) -> String? {
    let canonical = root.resolvingSymlinksInPath().standardizedFileURL
    var metadata = stat()
    guard Darwin.lstat(canonical.path, &metadata) == 0,
      (metadata.st_mode & S_IFMT) == S_IFDIR, metadata.st_ino != 0,
      metadata.st_birthtimespec.tv_sec > 0,
      let volume = try? canonical.resourceValues(forKeys: [.volumeUUIDStringKey])
        .volumeUUIDString, !volume.isEmpty
    else { return nil }
    let birth = metadata.st_birthtimespec
    return digest(Data("folder/\(volume)/\(metadata.st_ino)/\(birth.tv_sec)/\(birth.tv_nsec)".utf8))
  }

  static func notePath(_ value: String) throws -> String {
    let path = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !path.isEmpty, !path.hasSuffix("/") else { throw VaultIssue("Enter a note name.") }
    return path.lowercased().hasSuffix(".md") ? path : path + ".md"
  }

  /// A visible relative path without a newline or a reserved character (`\ : < > | ? *`).
  static func acceptsPath(_ path: String) -> Bool {
    !path.utf8.contains(0)
      && path.components(separatedBy: "/").allSatisfy({
        !$0.isEmpty && !$0.hasPrefix(".")
          && !$0.contains(where: { $0.isNewline || "\\:<>|?*".contains($0) })
      })
  }

  private func location(
    _ path: String, createParents: Bool = false, trash: Bool = false, checkFolderCase: Bool = false
  ) throws
    -> URL
  {
    guard Self.acceptsPath(path) else {
      throw VaultIssue("Use a relative path without hidden folders or reserved characters.")
    }
    let pieces = path.components(separatedBy: "/")
    var file = root
    let names = (trash ? [".trash", "Cairn"] : []) + pieces
    for (index, name) in names.enumerated() {
      file.appendPathComponent(name)
      let last = index == names.count - 1
      if let type = try? fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType {
        guard type != .typeSymbolicLink, last || type == .typeDirectory else {
          throw NoteError.unsafePath
        }
      } else if !last && createParents {
        if checkFolderCase {
          let parent = file.deletingLastPathComponent()
          let entries = try fm.contentsOfDirectory(atPath: parent.path)
          if let other = entries.first(where: {
            $0 != name && $0.caseInsensitiveCompare(name) == .orderedSame
              && (try? fm.attributesOfItem(atPath: parent.appending(path: $0).path)[.type] as? FileAttributeType)
                == .typeDirectory
          }) {
            throw VaultIssue("Use “" + other + "” instead of “" + name + "” in the note path.")
          }
        }
        try fm.createDirectory(at: file, withIntermediateDirectories: false)
      }
    }
    return file
  }

  func file(_ path: String) throws -> NoteFile {
    NoteFile(root: root, url: try location(path))
  }

  func create(_ path: String, data: Data = Data()) throws {
    let target = try location(path, createParents: true)
    try data.write(to: target, options: .withoutOverwriting)
  }

  /// Prefix of the hidden temporary file `installNew` writes beside its target.
  static let temporaryPrefix = ".cairn-"

  // Expose a fully written file without clobbering an external creation.
  func installNew(
    _ path: String, data: Data, createParents: Bool = true, checkFolderCase: Bool = false,
    beforePublish: () throws -> Void = {}
  ) throws {
    let target = try location(path, createParents: createParents, checkFolderCase: checkFolderCase)
    let temporary = target.deletingLastPathComponent().appending(
      path: Self.temporaryPrefix + UUID().uuidString)
    try data.write(to: temporary, options: .withoutOverwriting)
    defer { try? fm.removeItem(at: temporary) }
    try beforePublish()
    try fm.moveItem(at: temporary, to: target)
  }

  /// Remove `installNew` temporaries left by a crash mid-install. Vault scans
  /// skip hidden files, so they would otherwise accumulate unseen. Only exact
  /// `.cairn-<UUID>` regular files older than `age` are removed. An install
  /// writes its temporary and renames it immediately, so only a writer suspended
  /// for longer than `age` could lose one; its rename then fails visibly. Hidden folders
  /// (including `.obsidian` and the trash) are not searched.
  @discardableResult
  func sweepTemporaries(olderThan age: TimeInterval = 24 * 60 * 60, now: Date = Date()) -> Int {
    let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey]
    guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: keys) else { return 0 }
    var removed = 0
    for case let url as URL in walk {
      let name = url.lastPathComponent
      guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
      if values.isDirectory == true {
        if name.hasPrefix(".") { walk.skipDescendants() }
        continue
      }
      guard values.isRegularFile == true, name.hasPrefix(Self.temporaryPrefix),
        UUID(uuidString: String(name.dropFirst(Self.temporaryPrefix.count))) != nil,
        let modified = values.contentModificationDate, now.timeIntervalSince(modified) > age
      else { continue }
      // unlink(2), not removeItem: if the entry was swapped for a directory
      // since it was listed, this fails instead of deleting recursively.
      if unlink(url.path) == 0 { removed += 1 }
    }
    return removed
  }

  func folder(_ path: String) throws {
    try fm.createDirectory(
      at: location(path, createParents: true), withIntermediateDirectories: false)
  }

  func trash(_ path: String, expecting original: Data? = nil) throws {
    try requireNoRecording(path)
    if path.lowercased().hasSuffix(".cairnink"), hasDraft(path) {
      throw VaultIssue("Save or discard the drawing draft before moving it to Trash.")
    }
    let source = try file(path)
    let bytes = try source.read()
    if let original, original != bytes { throw NoteError.changed }
    let dest = try location(UUID().uuidString + "/" + path, createParents: true, trash: true)
    var coordination: NSError?
    var moved: Result<Void, Error>?
    NSFileCoordinator().coordinate(
      writingItemAt: source.url, options: .forMoving, error: &coordination
    ) { url in
      moved = Result {
        guard
          url.resolvingSymlinksInPath().standardizedFileURL
            == source.url.resolvingSymlinksInPath().standardizedFileURL,
          try Data(contentsOf: url) == bytes
        else { throw NoteError.changed }
        try fm.moveItem(at: url, to: dest)
      }
    }
    try NoteFile.coordinated(moved, error: coordination)
  }

  func trashed() throws -> [TrashEntry] {
    let dir = try location("placeholder", trash: true).deletingLastPathComponent()
    guard fm.fileExists(atPath: dir.path) else { return [] }
    return try scanTrash(root: dir.path).compactMap { item in
      let pair = item.split(separator: "/", maxSplits: 1)
      guard pair.count == 2, UUID(uuidString: String(pair[0])) != nil else { return nil }
      // The UUID folder is created for this deletion. The file retains its original dates.
      let removed = try? dir.appending(path: String(pair[0])).resourceValues(forKeys: [
        .creationDateKey
      ]).creationDate
      return TrashEntry(removed: removed, id: item, path: String(pair[1]))
    }
  }

  func restore(_ entry: TrashEntry) throws {
    guard !hasDraft(entry.path) else {
      throw VaultIssue("Save or discard the draft at the restore location first.")
    }
    let src = try location(entry.id, trash: true)
    guard entry.id.split(separator: "/", maxSplits: 1).last.map(String.init) == entry.path,
      try fm.attributesOfItem(atPath: src.path)[.type] as? FileAttributeType == .typeRegular
    else {
      throw NoteError.unsafePath
    }
    let dest = try location(entry.path, createParents: true)
    guard !fm.fileExists(atPath: dest.path) else {
      throw VaultIssue("A file already exists at " + entry.path)
    }
    try fm.moveItem(at: src, to: dest)
    // rmdir never removes a sibling file, even if one appears during cleanup.
    var directory = src.deletingLastPathComponent()
    for _ in entry.id.split(separator: "/").dropLast() {
      guard directory.path.withCString({ rmdir($0) }) == 0 else { break }
      directory.deleteLastPathComponent()
    }
  }

  private func draftURL(_ path: String, session: String? = nil) -> URL {
    recovery.appending(
      path: Self.digest(Data(path.utf8)) + (session.map { "." + $0 } ?? "") + ".draft")
  }

  /// True when any editor session (or an earlier version) kept a draft for `path`.
  func hasDraft(_ path: String) -> Bool {
    let key = Self.digest(Data(path.utf8))
    guard let names = try? fm.contentsOfDirectory(atPath: recovery.path) else { return false }
    return names.contains {
      $0.hasSuffix(".draft") && ($0 == key + ".draft" || $0.hasPrefix(key + "."))
    }
  }

  /// Something here still expects `path` as it is now: a kept draft, or an interrupted
  /// move with links to rewrite. Includes files an earlier version kept under `state`,
  /// which move to `recovery` only when the vault is next opened.
  func awaitsRecovery(_ path: String) -> Bool {
    let key = Self.digest(Data(path.utf8))
    // Another thread may be moving files from `state` to `recovery`, so look in that order.
    return [state, recovery].contains { folder in
      let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
      return names.contains {
        $0 == "move.json" || ($0.hasSuffix(".draft") && $0.hasPrefix(key + "."))
      }
    }
  }

  /// `path` as seen from every folder that contains it. Any of them can be a vault
  /// too, with drafts and moves of its own for the same file.
  static func containing(_ path: String, in root: URL) -> [(root: URL, path: String)] {
    // Drafts are keyed by the exact stored spelling, which URL would normalize.
    guard let resolved = realpath(root.path, nil) else { return [(root, path)] }
    defer { free(resolved) }
    let parts = (String(cString: resolved) + "/" + path).components(separatedBy: "/")
    guard parts.count > 2 else { return [] }
    return (2..<parts.count).map { depth in
      (URL(filePath: "/" + parts[1..<depth].joined(separator: "/")),
        parts[depth...].joined(separator: "/"))
    }
  }

  // The background indexer may retire an already-saved checkpoint while a
  // window is editing. Compare and replace it under the same lock.
  private static let canvasLock = NSLock()

  func replaceCanvasDraft(_ path: String, expecting previous: Draft?, with next: Draft?) throws {
    try Self.canvasLock.withLock {
      let current = try pendingDraft(path)
      // A concurrent scan may have already retired this saved checkpoint.
      if current == nil && next == nil { return }
      guard current == previous else { throw NoteError.changed }
      if let current, let previous, !current.body.utf8.elementsEqual(previous.body.utf8) {
        throw NoteError.changed
      }
      if let next {
        try checkpoint(next)
      } else {
        try clear(path)
      }
    }
  }

  func pendingDraft(_ path: String) throws -> Draft? {
    let url = draftURL(path)
    do {
      let value = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: url))
      guard value.path.utf8.elementsEqual(path.utf8) else { throw NoteError.unsafePath }
      return value
    } catch CocoaError.fileReadNoSuchFile { return nil }
  }

  static func draft(_ text: String, path: String, original: Data, session: String? = nil) -> Draft {
    Draft(path: path, base: digest(original), body: text, session: session)
  }

  /// Files an earlier version kept in the path-keyed folder that now live in `recovery`.
  private static func isRecoveryFile(_ name: String) -> Bool {
    name == "move.json" || [".draft", ".unresolved", ".unresolved.txt", ".archived-draft"]
      .contains { name.hasSuffix($0) }
  }

  /// Move drafts and move records written by an earlier version under the
  /// vault's path into its identity folder. A name already present there is
  /// left where it is and reported by `drafts` and `finishMove`.
  func adoptLegacyRecovery() {
    guard recovery != state,
      let names = try? fm.contentsOfDirectory(atPath: state.path),
      names.contains(where: Self.isRecoveryFile)
    else { return }
    guard (try? prepareState()) != nil else { return }
    for name in names where Self.isRecoveryFile(name) {
      let target = recovery.appending(path: name)
      guard !fm.fileExists(atPath: target.path) else { continue }
      try? fm.moveItem(at: state.appending(path: name), to: target)
    }
  }

  private func legacyLeftovers() -> [String] {
    guard recovery != state, let names = try? fm.contentsOfDirectory(atPath: state.path) else {
      return []
    }
    return names.filter(Self.isRecoveryFile).map { state.appending(path: $0).path }
  }

  // An unfinished clip stays local to its vault and note until inserted or discarded.
  func recordingDraft(_ path: String, create: Bool = false) throws -> URL {
    if create { try prepareState() }
    let key = Self.digest(Data(path.utf8))
    let legacy = recovery.appending(path: key + ".m4a")
    guard !fm.fileExists(atPath: legacy.path), fm.fileExists(atPath: recovery.path) else { return legacy }
    // A take keeps its UUID across retries and window handoffs, even for identical audio.
    let prefix = key + "."
    let names = try fm.contentsOfDirectory(atPath: recovery.path)
    if let name = names.sorted().first(where: {
      $0.hasPrefix(prefix) && $0.hasSuffix(".m4a")
        && UUID(uuidString: String($0.dropFirst(prefix.count).dropLast(4))) != nil
    }) { return recovery.appending(path: name) }
    return create ? recovery.appending(path: prefix + UUID().uuidString + ".m4a") : legacy
  }

  static func protectRecording(_ url: URL, using manager: FileManager = .default) throws {
    try excludeFromBackup(url)
    #if os(iOS)
      try manager.setAttributes(
        [.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url.path)
    #endif
  }

  func requireNoRecording(_ path: String) throws {
    if fm.fileExists(atPath: try recordingDraft(path).path) {
      throw VaultIssue("Open " + path + " for editing and insert or cancel its pending recording first.")
    }
  }

  /// Drafts and move journals hold plaintext note bodies. Keep them out of
  /// device backups (the vault itself is the backed-up copy) and unreadable
  /// while the device is locked unless already open.
  func prepareState() throws {
    try fm.createDirectory(at: recovery, withIntermediateDirectories: true)
    try Self.excludeFromBackup(recovery)
  }

  private static func excludeFromBackup(_ folder: URL) throws {
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    var directory = folder
    try directory.setResourceValues(excluded)
  }

  /// Apply the same protection to state written before it existed, such as
  /// drafts and archived moves from an earlier version. Best effort; see
  /// `privateWrite` for why macOS only gets the backup exclusion.
  func protectExistingState() {
    adoptLegacyRecovery()
    for folder in Set([state, recovery]) where fm.fileExists(atPath: folder.path) {
      try? Self.excludeFromBackup(folder)
      #if os(iOS)
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { continue }
        for item in items {
          try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: item.path)
        }
      #endif
    }
  }

  /// iOS: unreadable while locked unless already open; the app is not running
  /// then. macOS keeps apps (and share polling) running on a locked screen and
  /// enforces this class there, so the Mac relies on FileVault instead.
  #if os(iOS)
    static let privateWrite: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]
  #else
    static let privateWrite: Data.WritingOptions = [.atomic]
  #endif

  static func writePrivately(_ data: Data, to url: URL) throws {
    try data.write(to: url, options: privateWrite)
  }

  func checkpoint(_ text: String, path: String, original: Data, session: String? = nil) throws {
    try checkpoint(Self.draft(text, path: path, original: original, session: session))
  }

  static let checkpointLock = NSLock()

  func checkpoint(_ draft: Draft) throws {
    Self.checkpointLock.lock()
    defer { Self.checkpointLock.unlock() }
    try prepareState()
    try Self.writePrivately(
      JSONEncoder().encode(draft), to: draftURL(draft.path, session: draft.session))
  }

  /// Remove the draft one session kept for `path`. Other sessions' drafts stay.
  func clear(_ path: String, session: String? = nil) throws {
    let url = draftURL(path, session: session)
    if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
  }

  /// Sessions with an open drawing editor. Only they may remove their own draft,
  /// which can be the only copy of what they show as protected.
  static let openSessions = OSAllocatedUnfairLock(initialState: Set<String>())

  func currentDraft(_ listed: Draft) throws -> Draft? {
    let url = draftURL(listed.path, session: listed.session)
    do {
      let current = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: url))
      guard current.path.utf8.elementsEqual(listed.path.utf8), current.session == listed.session
      else { throw NoteError.unsafePath }
      return current
    } catch CocoaError.fileReadNoSuchFile { return nil }
  }

  /// The stored form of `draft`, or nil if it was removed or written again since.
  func stored(_ draft: Draft) throws -> Draft? {
    let url = draftURL(draft.path, session: draft.session)
    guard fm.fileExists(atPath: url.path) else { return nil }
    let kept = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: url))
    return kept.body.utf8.elementsEqual(draft.body.utf8) ? kept : nil
  }

  /// Remove another session's draft, unless its editor is still open or has
  /// written a newer revision since `draft` was read.
  func clear(resumed draft: Draft) throws {
    let id = draft.session ?? ""
    guard !Self.openSessions.withLock({ $0.contains(id) }), try stored(draft) != nil
    else { return }
    try fm.removeItem(at: draftURL(draft.path, session: draft.session))
  }

  func hasDraft(_ path: String, session: String) -> Bool {
    fm.fileExists(atPath: draftURL(path, session: session).path)
  }

  func draftDigest(_ path: String, session: String? = nil) throws -> String {
    Self.digest(try Data(contentsOf: draftURL(path, session: session)))
  }

  // Quarantine only the exact revision the user reviewed. Never overwrite a
  // newer checkpoint or the saved drawing to make recovery possible.
  @discardableResult func archiveDrawingDraft(_ path: String, expecting digest: String) throws
    -> URL
  {
    let key = Self.digest(Data(path.utf8)) + "."
    guard path.lowercased().hasSuffix(".cairnink"),
      let source = try fm.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
        .first(where: {
          $0.lastPathComponent.hasPrefix(key) && $0.pathExtension == "draft"
            && (try? Data(contentsOf: $0)).map(Self.digest) == digest
        })
    else { throw NoteError.changed }
    let target = recovery.appending(path: UUID().uuidString + ".archived-draft")
    try fm.moveItem(at: source, to: target)
    return target
  }

  /// Newest first, so the latest of several sessions' drafts for one note is recovered in place.
  /// `unreadable` receives the digest of the draft's path and, if readable, of its bytes.
  func drafts(warnings: inout [String], unreadable: (String, String?) -> Void = { _, _ in })
    -> [Draft]
  {
    adoptLegacyRecovery()
    for leftover in legacyLeftovers() where leftover.hasSuffix(".draft") {
      warnings.append("Draft from an earlier version retained at " + leftover)
    }
    guard fm.fileExists(atPath: recovery.path) else { return [] }
    do {
      let files = try fm.contentsOfDirectory(
        at: recovery, includingPropertiesForKeys: [.contentModificationDateKey])
      var drafts: [(Draft, Date)] = []
      for url in files where url.pathExtension == "draft" {
        do {
          let draft = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: url))
          guard draft.session.map({ UUID(uuidString: $0) != nil }) ?? true,
            draftURL(draft.path, session: draft.session).lastPathComponent
              == url.lastPathComponent
          else {
            throw NoteError.unsafePath
          }
          let modified =
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? .distantPast
          drafts.append((draft, modified))
        } catch {
          unreadable(
            String(url.lastPathComponent.prefix { $0 != "." }),
            (try? Data(contentsOf: url)).map(Self.digest))
          warnings.append(
            "Unreadable draft retained at \(url.path) · \(error.localizedDescription)")
        }
      }
      return drafts.sorted { $0.1 > $1.1 }.map(\.0)
    } catch {
      warnings.append("Could not list drafts in \(recovery.path) · \(error.localizedDescription)")
      return []
    }
  }

  // A concurrent external save must never be replaced by a recovered draft.
  // `separate` recovers into a copy even when the note is unchanged, for a
  // second session's draft of a note another draft already reopens in place.
  func recover(_ draft: Draft, separate: Bool = false) throws -> String {
    // A board may be missing or changed. Only the editor may publish a recovered copy.
    if draft.path.lowercased().hasSuffix(".canvas") {
      _ = try file(draft.path)
      _ = try inspectCanvas(source: draft.body)
      return draft.path
    }
    // Ink conflicts are resolved on explicit Save, after checking write access.
    if draft.path.lowercased().hasSuffix(".cairnink") {
      do { _ = try inspectInk(data: Data(draft.body.utf8)) } catch Failure.Invalid(let reason) {
        throw VaultIssue(reason)
      }
      return draft.path
    }
    let current = try file(draft.path)
    let bytes = fm.fileExists(atPath: current.url.path) ? try current.read() : nil
    if bytes == Data(draft.body.utf8) {
      try clear(draft.path, session: draft.session)
      return draft.path
    }
    if !separate, let bytes, Self.digest(bytes) == draft.base { return draft.path }
    let name =
      (draft.path as NSString).deletingPathExtension + " recovered " + UUID().uuidString.prefix(8)
      + ".md"
    try create(String(name), data: Data(draft.body.utf8))
    try clear(draft.path, session: draft.session)
    return String(name)
  }

  private var journal: URL { recovery.appending(path: "move.json") }

  func move(_ plan: MovePlan) throws {
    try requireNoRecording(plan.from)
    try requireNoRecording(plan.to)
    guard !fm.fileExists(atPath: journal.path) else {
      throw VaultIssue("Reopen this vault to finish the previous move.")
    }
    let destination = try location(plan.to)
    guard !fm.fileExists(atPath: destination.path) else {
      throw VaultIssue("This destination already exists.")
    }
    if let digest = plan.drawingDigest {
      let source = try file(plan.from).read(limit: 16 * 1024 * 1024)
      guard Self.digest(source) == digest else { throw NoteError.changed }
    }
    for path in [plan.from, plan.to] + plan.changes.map(\.path) {
      guard !hasDraft(path) else {
        throw VaultIssue("Save or discard the draft for " + path + " before moving.")
      }
    }
    for change in plan.changes {
      guard try file(change.path).read() == change.before else { throw NoteError.changed }
    }
    try prepareState()
    try Self.writePrivately(JSONEncoder().encode(plan), to: journal)
    do {
      let source = try location(plan.from)
      let target = try location(plan.to, createParents: true)
      var error: NSError?
      var result: Result<Void, Error>?
      NSFileCoordinator().coordinate(
        writingItemAt: source, options: .forMoving,
        writingItemAt: target, options: [], error: &error
      ) { old, new in
        result = Result {
          if let digest = plan.drawingDigest {
            guard Self.digest(try Data(contentsOf: old)) == digest else { throw NoteError.changed }
          }
          try fm.moveItem(at: old, to: new)
        }
      }
      try NoteFile.coordinated(result, error: error)
    } catch {
      try? fm.removeItem(at: journal)
      throw error
    }
    var warnings: [String] = []
    finishMove(warnings: &warnings)
  }

  /// Replay independent rewrites and retain unresolved evidence outside the active
  /// journal. A conflict must neither overwrite an external edit nor lock out the vault.
  func finishMove(warnings: inout [String]) {
    adoptLegacyRecovery()
    for leftover in legacyLeftovers() where !leftover.hasSuffix(".draft") {
      warnings.append("Move record from an earlier version retained at " + leftover)
    }
    if let files = try? fm.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil) {
      for item in files where item.pathExtension == "unresolved" {
        let detail = try? String(contentsOf: item.appendingPathExtension("txt"), encoding: .utf8)
        warnings.append((detail ?? "Unresolved move") + " · " + item.path)
      }
    }
    guard fm.fileExists(atPath: journal.path) else { return }
    // A journal that exists but cannot be read (for example, protected data
    // while the device is locked) is retried later, never archived.
    let recorded: Data
    do { recorded = try Data(contentsOf: journal) } catch {
      warnings.append(
        "Move pending · will retry when the journal is readable · " + error.localizedDescription)
      return
    }
    var failures: [String] = []
    do {
      let plan = try JSONDecoder().decode(MovePlan.self, from: recorded)
      let sourceExists = fm.fileExists(atPath: try location(plan.from).path)
      let destExists = fm.fileExists(atPath: try location(plan.to).path)
      guard sourceExists != destExists else {
        throw VaultIssue("Cannot determine move state for " + plan.from + " → " + plan.to)
      }
      if destExists {
        if let digest = plan.drawingDigest {
          let bytes = try file(plan.to).read(limit: 16 * 1024 * 1024)
          let rewritten = plan.changes.first { $0.path == plan.from }?.after
          guard Self.digest(bytes) == digest || bytes == rewritten else {
            throw VaultIssue("Drawing changed before links could be updated · " + plan.to)
          }
        }
        for change in plan.changes {
          let path = change.path == plan.from ? plan.to : change.path
          do {
            let note = try file(path)
            if try note.read() != change.after {
              try note.replace(change.after, expecting: change.before)
            }
          } catch {
            failures.append("Links not updated in " + path + " · " + error.localizedDescription)
          }
        }
      }
      if failures.isEmpty {
        try fm.removeItem(at: journal)
        return
      }
    } catch { failures.append("Interrupted move · " + error.localizedDescription) }
    let archived = recovery.appending(path: UUID().uuidString + ".unresolved")
    let detail = failures.joined(separator: "\n")
    do {
      try fm.moveItem(at: journal, to: archived)
      warnings.append(detail + " · " + archived.path)
      try? Self.writePrivately(Data(detail.utf8), to: archived.appendingPathExtension("txt"))
    } catch { warnings.append(detail + " · journal retained at " + journal.path) }
  }
}

/// Serialize checkpoint writes and explicit save/discard barriers. Pending
/// callbacks cannot restore an older draft after the user has cleared it.
@MainActor final class DraftPipeline: ObservableObject {
  /// Keys this editor's drafts, so another window's save of the same note
  /// cannot overwrite or remove them.
  let session = UUID().uuidString
  var historyWindow: (url: URL, lastSave: Data, until: ContinuousClock.Instant)?
  /// Typing pause before the draft is checkpointed and the note saved.
  let debounce: Duration
  /// Longest an unbroken burst of typing goes without a draft checkpoint.
  /// The note itself is still written only after a pause.
  let checkpointInterval: Duration

  init(debounce: Duration = .milliseconds(350), checkpointInterval: Duration = .seconds(2)) {
    self.debounce = debounce
    self.checkpointInterval = checkpointInterval
  }
  private let queue = DispatchQueue(label: "Cairn.draft", qos: .utility)
  private var pending: Task<Void, Never>?
  private var latest: (VaultDisk, String, Data, String)?
  private var revision = 0
  private var unprotectedSince: ContinuousClock.Instant?

  func schedule(
    disk: VaultDisk, path: String, original: Data, text: String,
    completion: @escaping () -> Void
  ) {
    cancel()
    latest = (disk, path, original, text)
    let token = revision
    let session = session
    let now = ContinuousClock.now
    if let since = unprotectedSince, now - since >= checkpointInterval {
      // Typing has not paused long enough for the debounce: protect the
      // burst so far. Serial with every other write, so a later clear wins.
      unprotectedSince = now
      queue.async { try? disk.checkpoint(text, path: path, original: original, session: session) }
    } else if unprotectedSince == nil {
      unprotectedSince = now
    }
    let debounce = debounce
    pending = Task { [weak self] in
      try? await Task.sleep(for: debounce)
      guard !Task.isCancelled, let self, token == revision else { return }
      let protected = await withCheckedContinuation { continuation in
        self.queue.async {
          do {
            try disk.checkpoint(text, path: path, original: original, session: session)
            continuation.resume(returning: true)
          } catch {
            continuation.resume(returning: false)
          }
        }
      }
      guard !Task.isCancelled, token == revision else { return }
      unprotectedSince = nil
      // Keep the bytes available for a synchronous retry if the note write also fails.
      if protected { latest = nil }
      completion()
    }
  }

  private func cancel() {
    pending?.cancel()
    pending = nil
    latest = nil
    revision += 1
  }

  func flush() throws {
    guard let (disk, path, original, text) = latest else { return }
    cancel()
    unprotectedSince = nil
    do {
      try queue.sync {
        try disk.checkpoint(text, path: path, original: original, session: session)
      }
    } catch {
      latest = (disk, path, original, text)
      throw error
    }
  }

  func clear(disk: VaultDisk, path: String) throws {
    cancel()
    unprotectedSince = nil
    try queue.sync { try disk.clear(path, session: session) }
  }

  /// Take over a draft kept by an earlier editor (or app version) that is
  /// being reopened in this one, so this session's save or discard removes it.
  func adopt(_ draft: Draft, disk: VaultDisk) throws {
    guard draft.session != session else { return }
    try queue.sync {
      try disk.checkpoint(
        Draft(path: draft.path, base: draft.base, body: draft.body, session: session))
      try disk.clear(draft.path, session: draft.session)
    }
  }
}

extension VaultDisk {
  func recognitionURL(_ digest: String) -> URL {
    state.appending(path: "Recognition").appending(path: digest + ".txt")
  }

  private func recognitionMarker(_ path: String) -> URL {
    state.appending(path: "Recognition").appending(path: Self.digest(Data(path.utf8)) + ".version")
  }

  func trackRecognition(path: String, digest: String?) throws {
    let url = recognitionMarker(path)
    if let digest {
      if (try? String(contentsOf: url, encoding: .utf8)) != digest {
        try Data(digest.utf8).write(to: url, options: .atomic)
      }
    } else if fm.fileExists(atPath: url.path) {
      try fm.removeItem(at: url)
    }
  }

  func hasOlderRecognition(path: String, digest: String) -> Bool {
    guard let prior = try? String(contentsOf: recognitionMarker(path), encoding: .utf8),
      prior != digest, prior.count == 64, prior.allSatisfy(\.isHexDigit)
    else { return false }
    return fm.fileExists(atPath: recognitionURL(prior).path)
  }

  func storeRecognition(_ text: String, for bytes: Data) throws {
    let url = recognitionURL(Self.digest(bytes))
    if text.isEmpty {
      if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
    } else {
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: url, options: .atomic)
    }
  }
}
