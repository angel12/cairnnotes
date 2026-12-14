import CryptoKit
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
struct VaultDisk {
  let root: URL
  private let fm = FileManager.default
  private static func digest(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }
  private var state: URL {
    URL.applicationSupportDirectory.appending(path: "Recovery").appending(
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

  func trash(_ path: String) throws {
    let source = try file(path)
    _ = try source.read()
    let dest = try location(UUID().uuidString + "/" + path, createParents: true, trash: true)
    try fm.moveItem(at: source.url, to: dest)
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
  }

  private func draftURL(_ path: String) -> URL {
    state.appending(path: Self.digest(Data(path.utf8)) + ".draft")
  }

  func checkpoint(_ text: String, path: String, original: Data) throws {
    try fm.createDirectory(at: state, withIntermediateDirectories: true)
    let draft = Draft(path: path, base: Self.digest(original), body: text)
    try JSONEncoder().encode(draft).write(to: draftURL(path), options: .atomic)
  }

  func clear(_ path: String) throws {
    let url = draftURL(path)
    if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
  }

  func drafts() throws -> [Draft] {
    guard fm.fileExists(atPath: state.path) else { return [] }
    return try fm.contentsOfDirectory(at: state, includingPropertiesForKeys: nil).filter {
      $0.pathExtension == "draft"
    }.map {
      try JSONDecoder().decode(Draft.self, from: Data(contentsOf: $0))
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
    try fm.createDirectory(at: state, withIntermediateDirectories: true)
    try JSONEncoder().encode(plan).write(to: journal, options: .atomic)
    do {
      try fm.moveItem(at: location(plan.from), to: location(plan.to, createParents: true))
    } catch {
      try? fm.removeItem(at: journal)
      throw error
    }
    try finishMove()
  }

  func finishMove() throws {
    guard fm.fileExists(atPath: journal.path) else { return }
    let plan = try JSONDecoder().decode(MovePlan.self, from: Data(contentsOf: journal))
    if fm.fileExists(atPath: try location(plan.from).path) {
      guard !fm.fileExists(atPath: try location(plan.to).path) else { throw NoteError.changed }
      try fm.removeItem(at: journal)
      return
    }
    guard fm.fileExists(atPath: try location(plan.to).path) else { throw NoteError.changed }
    for change in plan.changes {
      let note = try file(change.path == plan.from ? plan.to : change.path)
      if try note.read() != change.after {
        try note.replace(change.after, expecting: change.before)
      }
    }
    try fm.removeItem(at: journal)
  }
}
