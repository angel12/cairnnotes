import Combine
import CryptoKit
import Darwin
import Foundation

struct VaultIssue: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

struct TrashEntry: Identifiable {
  let id: String
  let path: String
}

struct Draft: Codable {
  let path: String
  let base: String
  let body: String
}

struct MovePlan: Codable, Identifiable {
  struct Change: Codable {
    let path: String
    let before: Data
    let after: Data
  }
  var id: String { from }
  let from: String
  let to: String
  let changes: [Change]
}

/// Disk mutations are scoped to visible relative paths. Only our trash has a hidden prefix.
struct VaultDisk: Sendable {
  let root: URL
  private var fm: FileManager { .default }
  private static func digest(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }
  let state: URL
  init(root: URL, recoveryRoot: URL = URL.applicationSupportDirectory.appending(path: "Recovery")) {
    self.root = root
    state = recoveryRoot.appending(
      path: Self.digest(Data(root.standardizedFileURL.path.utf8)))
  }

  static func notePath(_ value: String) throws -> String {
    let path = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !path.isEmpty, !path.hasSuffix("/") else { throw VaultIssue("Enter a note name.") }
    return path.lowercased().hasSuffix(".md") ? path : path + ".md"
  }

  private func location(_ path: String, createParents: Bool = false, trash: Bool = false) throws
    -> URL
  {
    let pieces = path.components(separatedBy: "/")
    guard
      !path.utf8.contains(0),
      pieces.allSatisfy({
        !$0.isEmpty && !$0.hasPrefix(".")
          && !$0.contains(where: { $0.isNewline || "\\:<>|?*".contains($0) })
      })
    else { throw VaultIssue("Use a relative path without hidden folders or reserved characters.") }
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
  func installNew(_ path: String, data: Data) throws {
    let target = try location(path, createParents: true)
    let temporary = target.deletingLastPathComponent().appending(
      path: Self.temporaryPrefix + UUID().uuidString)
    try data.write(to: temporary, options: .withoutOverwriting)
    defer { try? fm.removeItem(at: temporary) }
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

  func paste(_ bytes: Data, beside path: String) throws -> String {
    let name = "Image-" + UUID().uuidString + ".png"
    let relative = ((path as NSString).deletingLastPathComponent as NSString)
      .appendingPathComponent(name)
    try create(relative, data: bytes)
    return "![[\(name)]]"
  }

  func trash(_ path: String, expecting original: Data? = nil) throws {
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
    if let coordination { throw coordination }
    guard let moved else { throw NoteError.unavailable }
    try moved.get()
  }

  func trashed() throws -> [TrashEntry] {
    let dir = try location("placeholder", trash: true).deletingLastPathComponent()
    guard fm.fileExists(atPath: dir.path) else { return [] }
    return try scan(root: dir.path).compactMap { item in
      let pair = item.split(separator: "/", maxSplits: 1)
      guard pair.count == 2, UUID(uuidString: String(pair[0])) != nil else { return nil }
      return TrashEntry(id: item, path: String(pair[1]))
    }
  }

  func restore(_ entry: TrashEntry) throws {
    let src = try location(entry.id, trash: true)
    let dest = try location(entry.path, createParents: true)
    try fm.moveItem(at: src, to: dest)
    // rmdir never removes a sibling file, even if one appears during cleanup.
    var directory = src.deletingLastPathComponent()
    for _ in entry.id.split(separator: "/").dropLast() {
      guard directory.path.withCString({ rmdir($0) }) == 0 else { break }
      directory.deleteLastPathComponent()
    }
  }

  private func draftURL(_ path: String) -> URL {
    state.appending(path: Self.digest(Data(path.utf8)) + ".draft")
  }

  static func draft(_ text: String, path: String, original: Data) -> Draft {
    Draft(path: path, base: digest(original), body: text)
  }

  /// Drafts and move journals hold plaintext note bodies. Keep them out of
  /// device backups (the vault itself is the backed-up copy) and unreadable
  /// while the device is locked unless already open.
  private func prepareState() throws {
    try fm.createDirectory(at: state, withIntermediateDirectories: true)
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    var directory = state
    try directory.setResourceValues(excluded)
  }

  /// Apply the same protection to state written before it existed, such as
  /// drafts and archived moves from an earlier version. Best effort; see
  /// `privateWrite` for why macOS only gets the backup exclusion.
  func protectExistingState() {
    guard fm.fileExists(atPath: state.path) else { return }
    try? prepareState()
    guard let items = try? fm.contentsOfDirectory(at: state, includingPropertiesForKeys: nil)
    else { return }
    #if os(iOS)
      for item in items {
        try? fm.setAttributes(
          [.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: item.path)
      }
    #endif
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

  func checkpoint(_ text: String, path: String, original: Data) throws {
    try prepareState()
    let draft = Self.draft(text, path: path, original: original)
    try Self.writePrivately(JSONEncoder().encode(draft), to: draftURL(path))
  }

  func clear(_ path: String) throws {
    let url = draftURL(path)
    if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
  }

  func drafts(warnings: inout [String]) -> [Draft] {
    guard fm.fileExists(atPath: state.path) else { return [] }
    do {
      let files = try fm.contentsOfDirectory(at: state, includingPropertiesForKeys: nil)
      var drafts: [Draft] = []
      for url in files where url.pathExtension == "draft" {
        do {
          let draft = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: url))
          guard draftURL(draft.path).lastPathComponent == url.lastPathComponent else {
            throw NoteError.unsafePath
          }
          drafts.append(draft)
        } catch {
          warnings.append(
            "Unreadable draft retained at \(url.path) · \(error.localizedDescription)")
        }
      }
      return drafts
    } catch {
      warnings.append("Could not list drafts in \(state.path) · \(error.localizedDescription)")
      return []
    }
  }

  // A concurrent external save must never be replaced by a recovered draft.
  func recover(_ draft: Draft) throws -> String {
    let current = try file(draft.path)
    let bytes = fm.fileExists(atPath: current.url.path) ? try current.read() : nil
    if bytes == Data(draft.body.utf8) {
      try clear(draft.path)
      return draft.path
    }
    if let bytes, Self.digest(bytes) == draft.base { return draft.path }
    let name =
      (draft.path as NSString).deletingPathExtension + " recovered " + UUID().uuidString.prefix(8)
      + ".md"
    try create(String(name), data: Data(draft.body.utf8))
    try clear(draft.path)
    return String(name)
  }

  private var journal: URL { state.appending(path: "move.json") }

  func move(_ plan: MovePlan) throws {
    guard !fm.fileExists(atPath: journal.path) else {
      throw VaultIssue("Reopen this vault to finish the previous move.")
    }
    let destination = try location(plan.to)
    guard !fm.fileExists(atPath: destination.path) else {
      throw VaultIssue("This destination already exists.")
    }
    for change in plan.changes {
      guard try file(change.path).read() == change.before else { throw NoteError.changed }
    }
    try prepareState()
    try Self.writePrivately(JSONEncoder().encode(plan), to: journal)
    do {
      try fm.moveItem(at: location(plan.from), to: location(plan.to, createParents: true))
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
    if let files = try? fm.contentsOfDirectory(at: state, includingPropertiesForKeys: nil) {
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
    let archived = state.appending(path: UUID().uuidString + ".unresolved")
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
  private let queue = DispatchQueue(label: "Cairn.draft", qos: .utility)
  private var pending: Task<Void, Never>?
  private var latest: (VaultDisk, String, Data, String)?
  private var revision = 0

  func schedule(
    disk: VaultDisk, path: String, original: Data, text: String,
    completion: @escaping () -> Void
  ) {
    cancel()
    latest = (disk, path, original, text)
    let token = revision
    pending = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(350))
      guard !Task.isCancelled, let self, token == revision else { return }
      let protected = await withCheckedContinuation { continuation in
        self.queue.async {
          do {
            try disk.checkpoint(text, path: path, original: original)
            continuation.resume(returning: true)
          } catch {
            continuation.resume(returning: false)
          }
        }
      }
      guard !Task.isCancelled, token == revision else { return }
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
    do { try queue.sync { try disk.checkpoint(text, path: path, original: original) } } catch {
      latest = (disk, path, original, text)
      throw error
    }
  }

  func clear(disk: VaultDisk, path: String) throws {
    cancel()
    try queue.sync { try disk.clear(path) }
  }
}
