import Foundation
import PencilKit
import SwiftUI

extension SavedPair {
  @MainActor static func requireInkAccess(_ root: URL, path: String) throws {
    try requireInkAccess(root, paths: [path])
  }

  @MainActor static func requireInkAccess(_ root: URL, paths: [String]) throws {
    let keys = paths.map { linkKey(path: $0) }
    for entry in try read(root) {
      let prefix = linkKey(path: entry.folder) + "/"
      guard entry.folder.isEmpty || keys.contains(where: { $0.hasPrefix(prefix) }) else { continue }
      try entry.checkFolder(root)
      try entry.checkInkRole(UserDefaults.standard.string(forKey: entry.pair.roleKey))
    }
  }

  func checkInkRole(_ role: String?) throws {
    guard pair.invitation != true, role == "editor" || (pair.folderOnly != true && role == "legacy")
    else {
      throw VaultIssue(
        role == "viewer"
          ? "Viewers cannot change files in this folder."
          : "Preview sync to confirm edit access for this folder.")
    }
  }
}

extension InkDocument.Page {
  static func blank(like source: Self? = nil) -> Self {
    .init(
      id: UUID().uuidString, width: standard.width, height: standard.height,
      strokes: [], boxes: [], pins: [], paperTemplate: source?.paperTemplate,
      infiniteCanvas: source?.infiniteCanvas)
  }

  // Panning alone never changes the saved sheet or creates undo history.
  mutating func expandForLabelsAndPins() {
    for pin in pins { expand(to: CGRect(x: pin.x, y: pin.y, width: 0, height: 0)) }
    for box in boxes {
      expand(to: CGRect(x: box.x, y: box.y, width: box.width, height: box.height))
    }
  }

  mutating func expandForInk(previous: Self) throws {
    for (i, stroke) in strokes.enumerated() {
      if previous.isInfinite, previous.id == id, previous.strokes.indices.contains(i),
        previous.strokes[i] == stroke
      {
        continue
      }
      let rect = try stroke.pencilStroke().renderBounds
      expand(to: rect)
    }
  }

  private mutating func expand(to rect: CGRect) {
    guard !rect.isNull else { return }
    let old = bounds
    let left = min(old.minX, max(-Self.limit, floor(rect.minX / 256) * 256))
    let top = min(old.minY, max(-Self.limit, floor(rect.minY / 256) * 256))
    let right = max(old.maxX, min(Self.limit, ceil(rect.maxX / 256) * 256))
    let bottom = max(old.maxY, min(Self.limit, ceil(rect.maxY / 256) * 256))
    if left < old.minX { canvasLeft = left }
    if top < old.minY { canvasTop = top }
    width = right - left
    height = bottom - top
  }
}

extension VaultDisk {
  static func inkPath(_ name: String) throws -> String {
    let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, !value.hasSuffix("/"),
      (value as NSString).lastPathComponent.lowercased() != ".cairnink"
    else { throw VaultIssue("Enter a drawing name.") }
    return VaultIndex.isInk(value) ? value : value + ".cairnink"
  }

  func createInk(
    _ path: String, paper: InkDocument.Paper = .blank, infiniteCanvas: Bool = false
  ) throws {
    guard VaultIndex.isInk(path) else { throw NoteError.unsafePath }
    var page = InkDocument.Page.blank()
    if paper != .blank { page.paperTemplate = paper }
    if infiniteCanvas { page.infiniteCanvas = true }
    let data = try InkDocument(pages: [page]).encoded()
    _ = try inspectInk(data: data)
    try installNew(path, data: data)
  }

  func fixedLink(path: String, pageID: String, pin: InkDocument.Pin) throws -> String {
    let bytes = try VaultIndex.readDrawing(file(path)).data
    let fragment = "page=\(pageID)&x=\(pin.x)&y=\(pin.y)"
    guard !(try InkDocument.read(bytes)).location(fragment).missing else {
      throw VaultIssue("Save this page and its current size before copying this location.")
    }
    return InkLink.wiki(path, fragment: fragment)
  }

  func saveInk(path: String, base: String, bytes: Data) throws -> String {
    guard VaultIndex.isInk(path) else { throw NoteError.unsafePath }
    _ = try inspectInk(data: bytes)
    let file = try file(path)
    if FileManager.default.fileExists(atPath: file.url.path) {
      let current = try file.read(limit: InkDocument.byteLimit)
      if current == bytes { return path }
      if Self.digest(current) == base {
        do {
          try file.replace(bytes, expecting: current)
          return path
        } catch NoteError.changed {
          // Keep the newer version.
        }
      }
    }
    let copy =
      (path as NSString).deletingPathExtension + " recovered " + UUID().uuidString.prefix(8)
      + ".cairnink"
    try installNew(String(copy), data: bytes)
    return String(copy)
  }
}

enum InkLink {
  static func wiki(_ path: String, fragment: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~/"))
    return "[[/" + (path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path) + "#"
      + fragment + "]]"
  }
}

// Accessed only on the session's serial checkpoint queue. A flush or Save
// queued behind an in-flight checkpoint reuses that exact revision.
private final class InkCheckpoint: @unchecked Sendable {
  private var cached: (UUID, Data)?
  func protect(
    _ id: UUID, disk: VaultDisk, path: String, base: String, original: Data, document: InkDocument
  ) throws -> Data {
    if let cached, cached.0 == id { return cached.1 }
    let data = try writeInk(original: original, edited: document.encoded())
    try disk.checkpoint(Draft(path: path, base: base, body: String(decoding: data, as: UTF8.self)))
    cached = (id, data)
    return data
  }
}

@MainActor final class InkSession: ObservableObject, Identifiable {
  struct State {
    var document: InkDocument
    var index: Int
    var checkedSizeBound: Int?
    var page: InkDocument.Page {
      get { document.pages[index] }
      set { document.pages[index] = newValue }
    }
  }
  let id = UUID()
  let disk: VaultDisk
  let path: String
  let recovered: Bool
  var prepareCanvas: (() throws -> Void)?
  var resumeCanvas: (() -> Void)?
  private let checkpointCache = InkCheckpoint()
  private var contentID = UUID()
  private var protectedID: UUID?
  private let original: Data
  private let base: String
  @Published private(set) var current: State
  @Published private(set) var dirty: Bool
  @Published private(set) var canvasRevision = UUID()
  @Published var status: String
  @Published var issue: String?
  @Published private(set) var saving = false
  private var undoStack: [State] = []
  private var redoStack: [State] = []
  var canUndo: Bool { !undoStack.isEmpty }
  var canRedo: Bool { !redoStack.isEmpty }
  private var pending: Task<Void, Never>?
  private let queue = DispatchQueue(label: "Cairn.ink.checkpoints", qos: .userInitiated)
  private var revision = 0

  init(
    disk: VaultDisk, path: String, bytes: Data, document: InkDocument, index: Int,
    draft: Draft? = nil
  ) {
    self.disk = disk
    self.path = path
    recovered = draft != nil
    self.original = bytes
    self.base = draft?.base ?? VaultDisk.digest(bytes)
    current = State(document: document, index: index)
    dirty = draft != nil
    status = draft == nil ? "Saved locally" : "Recovered draft · save or discard"
  }

  @discardableResult
  func edit(resetCanvas: Bool = false, coalesce: Bool = false, _ change: (inout State) -> Void)
    -> Bool
  {
    guard !saving else { return false }
    var candidate = current
    change(&candidate)
    do {
      if candidate.page.isInfinite {
        candidate.page.expandForLabelsAndPins()
      }
      try candidate.document.validate(previous: current.document)
      if candidate.page.isInfinite {
        try candidate.page.expandForInk(previous: current.page)
      }
      // Include original metadata in the budget. Only do the expensive full
      // encoding when the conservative projection approaches the file limit.
      let bound = candidate.document.encodingBound() + original.count
      if bound >= InkDocument.byteLimit {
        let incremental =
          current.checkedSizeBound.map {
            $0 + candidate.document.encodingBound(since: current.document)
          } ?? bound
        if incremental >= InkDocument.byteLimit {
          candidate.checkedSizeBound = try writeInk(
            original: original, edited: candidate.document.encoded()
          ).count
        } else {
          candidate.checkedSizeBound = incremental
        }
      } else {
        candidate.checkedSizeBound = nil
      }
    } catch {
      issue = error.localizedDescription
      return false
    }
    if !coalesce { undoStack.append(current) }
    if undoStack.count > 50 { undoStack.removeFirst() }
    redoStack.removeAll()
    current = candidate
    changed(resetCanvas)
    return true
  }

  @discardableResult
  func updateBox(_ id: String, coalesce: Bool = false, _ change: (inout InkDocument.Box) -> Void)
    -> Bool
  {
    guard let i = current.page.boxes.firstIndex(where: { $0.id == id }) else { return false }
    return edit(coalesce: coalesce) { change(&$0.page.boxes[i]) }
  }

  // All typing in a newly opened box is a single undo group. Drop that
  // group only when removing the empty box exactly restores the prior state.
  func abandonEmptyBox(_ id: String, previouslyDirty: Bool) {
    guard !saving, let old = undoStack.last,
      let i = current.page.boxes.firstIndex(where: { $0.id == id && $0.text.isEmpty })
    else { return }
    var restored = current
    restored.page.boxes.remove(at: i)
    guard restored.index == old.index else { return }
    if restored.page.isInfinite {
      restored.page.canvasLeft = old.page.canvasLeft
      restored.page.canvasTop = old.page.canvasTop
      restored.page.width = old.page.width
      restored.page.height = old.page.height
    }
    guard restored.document == old.document else { return }
    current = old
    undoStack.removeLast()
    changed(false)
    do {
      if previouslyDirty {
        try flush()
      } else {
        try discard()
        status = "Saved locally"
      }
    } catch { issue = error.localizedDescription }
  }

  func removeBox(_ id: String) {
    guard let i = current.page.boxes.firstIndex(where: { $0.id == id }) else { return }
    edit { $0.page.boxes.remove(at: i) }
  }

  func setInfiniteCanvas(_ enabled: Bool) {
    let page = current.page
    let size = InkDocument.Page.standard
    if !enabled {
      do {
        let target = CGRect(origin: .zero, size: size)
        for stroke in page.strokes {
          let rect = try stroke.pencilStroke().renderBounds
          // An imported canvas can have ink beyond its recorded bounds. Fixed pages
          // already clip strokes at their edges, so only protect the visible portion.
          let ink = page.isInfinite ? rect : rect.intersection(page.bounds)
          if !ink.isNull && !target.contains(ink) {
            throw InkError.limit("Move ink inside the default page before resizing.")
          }
        }
        guard
          page.boxes.allSatisfy({
            $0.x >= 0 && $0.y >= 0 && $0.x + $0.width <= size.width
              && $0.y + $0.height <= size.height
          }
          ),
          page.pins.allSatisfy({
            $0.x >= 0 && $0.y >= 0 && $0.x <= size.width && $0.y <= size.height
          })
        else {
          throw InkError.limit("Move labels and pins inside the default page before resizing.")
        }
      } catch {
        issue = error.localizedDescription
        return
      }
    }
    edit(resetCanvas: true) {
      $0.page.infiniteCanvas = enabled
      if !enabled {
        $0.page.canvasLeft = 0
        $0.page.canvasTop = 0
        $0.page.width = size.width
        $0.page.height = size.height
      }
    }
  }

  func movePage(_ delta: Int) {
    let next = current.index + delta
    guard current.document.pages.indices.contains(next) else { return }
    edit(resetCanvas: true) { state in
      state.document.pages.swapAt(state.index, next)
      state.index = next
    }
  }

  func select(_ index: Int) {
    guard current.document.pages.indices.contains(index) else { return }
    current.index = index
    canvasRevision = UUID()
  }

  func undo() {
    guard !saving, let prior = undoStack.popLast() else { return }
    redoStack.append(current)
    current = prior
    changed(true)
  }

  func redo() {
    guard !saving, let next = redoStack.popLast() else { return }
    undoStack.append(current)
    current = next
    changed(true)
  }

  private func cancel() {
    pending?.cancel()
    pending = nil
    revision += 1
  }

  private func changed(_ reset: Bool) {
    if reset { canvasRevision = UUID() }
    contentID = UUID()
    dirty = true
    status = "Unsaved"
    cancel()
    let token = revision
    let delay = current.document.encodingBound() > 4 * 1024 * 1024 ? 800 : 350
    pending = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
      guard let self, self.revision == token else { return }
      let checkpoint = self.checkpoint()
      let error: String? = await withCheckedContinuation { continuation in
        self.queue.async {
          do {
            try checkpoint()
            continuation.resume(returning: nil)
          } catch { continuation.resume(returning: error.localizedDescription) }
        }
      }
      guard token == self.revision else { return }
      if error == nil {
        self.pending = nil
        self.protectedID = self.contentID
      }
      self.status = error.map { "Draft unavailable · " + $0 } ?? "Draft protected"
    }
  }

  private func checkpoint() -> @Sendable () throws -> Void {
    let document = current.document
    return { [disk, path, original, base, checkpointCache, contentID] in
      _ = try checkpointCache.protect(
        contentID, disk: disk, path: path, base: base, original: original, document: document)
    }
  }

  // Enqueue immediately on the same serial queue as save and discard.
  // A later edit wins over stale status updates from this snapshot.
  func flushOnInactive() async {
    guard dirty, !saving, protectedID != contentID else { return }
    cancel()
    let token = revision
    let work = checkpoint()
    let failure: String? = await withCheckedContinuation { continuation in
      queue.async {
        do {
          try work()
          continuation.resume(returning: nil)
        } catch { continuation.resume(returning: error.localizedDescription) }
      }
    }
    guard revision == token else { return }
    if let failure {
      status = "Draft unavailable · " + failure
      issue = failure
    } else {
      protectedID = contentID
      status = "Draft protected"
    }
  }

  func flush() throws {
    guard dirty, !saving, protectedID != contentID else { return }
    cancel()
    let work = checkpoint()
    do {
      try queue.sync { try work() }
      protectedID = contentID
      status = "Draft protected"
    } catch {
      status = "Draft unavailable · " + error.localizedDescription
      throw error
    }
  }

  func discard() throws {
    cancel()
    try queue.sync { try disk.clear(path) }
    dirty = false
  }

  func save() async throws -> String {
    guard !saving else { throw VaultIssue("Already saving.") }
    try SavedPair.requireInkAccess(disk.root, path: path)
    try prepareCanvas?()
    saving = true
    defer {
      saving = false
      resumeCanvas?()
    }
    cancel()
    let document = current.document
    let result: String = try await withCheckedThrowingContinuation { continuation in
      queue.async { [disk, original, path, base, checkpointCache, contentID] in
        continuation.resume(
          with: Result {
            let data = try checkpointCache.protect(
              contentID, disk: disk, path: path, base: base, original: original, document: document)
            let target = try disk.saveInk(path: path, base: base, bytes: data)
            try disk.clear(path)
            return target
          })
      }
    }
    dirty = false
    return result
  }
}
