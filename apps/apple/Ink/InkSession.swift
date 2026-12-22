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
  static func blank(paper: InkDocument.Paper? = nil) -> Self {
    .init(
      id: UUID().uuidString, width: standard.width, height: standard.height,
      strokes: [], boxes: [], pins: [], paperTemplate: paper)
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
    var page = InkDocument.Page.blank(paper: paper == .blank ? nil : paper)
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

// Accessed only on the session's serial checkpoint queue, except `isKept`. A flush or Save
// queued behind an in-flight checkpoint reuses that exact revision.
private final class InkCheckpoint: @unchecked Sendable {
  /// Keys this editor's draft, so another window's save or discard of the
  /// same drawing cannot overwrite or remove it.
  private let session = UUID().uuidString
  /// The draft this editor resumed. Its own checkpoint takes over from it.
  private var resumed: Draft?
  private var cached: (UUID, Data)?
  private var installed: VaultSync.Drawing?
  private var pendingChanges: InkContributions?

  init(resumed: Draft?) {
    self.resumed = resumed
    VaultDisk.openSessions.withLock { [session] in _ = $0.insert(session) }
  }

  deinit { close() }

  func close() { VaultDisk.openSessions.withLock { [session] in _ = $0.remove(session) } }

  /// Take a copy of the resumed draft. Its writer, or another editor that
  /// resumed it, can remove or replace the original at any time.
  func adopt(_ disk: VaultDisk) throws {
    guard let resumed else { return }
    // The stored draft can record a prior base that the index resolved.
    try write((try? disk.stored(resumed)) ?? resumed, disk: disk)
  }

  // The library can clear or archive this draft while the editor is open.
  func isKept(_ disk: VaultDisk, path: String) -> Bool { disk.hasDraft(path, session: session) }

  private func releaseResumed(_ disk: VaultDisk) throws {
    guard let resumed else { return }
    try disk.clear(resumed: resumed)
    self.resumed = nil
  }

  private func write(_ draft: Draft, disk: VaultDisk) throws {
    var draft = draft
    draft.session = session
    try disk.checkpoint(draft)
    // The edits are safe either way. A leftover is offered again later.
    try? releaseResumed(disk)
  }

  func clear(_ disk: VaultDisk, path: String) throws {
    cached = nil
    try disk.clear(path, session: session)
    try releaseResumed(disk)
  }

  // The canvas may still show an older revision during a gesture. Always
  // checkpoint local edits over the latest file, including other writers' ink.
  func protectTogether(
    _ changes: InkContributions, initial: VaultSync.Drawing,
    disk: VaultDisk, path: String
  ) throws {
    let drawing = installed ?? initial
    let merged = try changes.applying(to: drawing.document)
    if merged == drawing.document {
      try clear(disk, path: path)
    } else {
      try writeDraft(merged, over: drawing, disk: disk, path: path)
    }
    // Undo can restore the current file while an earlier addition is uploading.
    // Retain the intent so it is reapplied when that upload lands.
    pendingChanges = changes
  }

  private func writeDraft(
    _ document: InkDocument, over drawing: VaultSync.Drawing, prior: Data? = nil,
    disk: VaultDisk, path: String
  ) throws {
    let data =
      document == drawing.document
      ? drawing.bytes : try writeInk(original: drawing.bytes, edited: document.encoded())
    try write(
      Draft(
        path: path, base: VaultDisk.digest(drawing.bytes),
        body: String(decoding: data, as: UTF8.self), priorInkBase: prior.map(VaultDisk.digest)),
      disk: disk)
  }

  // Serialize the file swap with autosaves. Stage a matching checkpoint first
  // so even a process exit immediately after replacement is recoverable.
  func install(
    _ next: VaultSync.Drawing, file: NoteFile, prior: Data,
    disk: VaultDisk, path: String
  ) throws {
    let merged = try pendingChanges?.applying(to: next.document)
    if let merged {
      try writeDraft(merged, over: next, prior: prior, disk: disk, path: path)
    }
    try file.replace(next.bytes, expecting: prior)
    installed = next
    if merged == next.document {
      try clear(disk, path: path)
      pendingChanges = nil
    }
  }

  func protect(
    _ id: UUID, disk: VaultDisk, path: String, base: String, original: Data, document: InkDocument
  ) throws -> Data {
    if let cached, cached.0 == id, isKept(disk, path: path) { return cached.1 }
    let data = try writeInk(original: original, edited: document.encoded())
    try write(
      Draft(path: path, base: base, body: String(decoding: data, as: UTF8.self)), disk: disk)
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
  private let checkpointCache: InkCheckpoint
  private var contentID = UUID()
  private var protectedID: UUID?
  private var original: Data
  private var base: String
  @Published private(set) var current: State
  @Published private(set) var dirty: Bool
  @Published private(set) var canvasRevision = UUID()
  @Published var status: String
  @Published var issue: String?
  @Published private(set) var saving = false
  private var undoStack: [State] = []
  private var redoStack: [State] = []
  let together: InkTogether?
  private var exchanging = false
  // Local edits and peers' commits wake the Draw together loop early.
  private var nap: (id: UUID, wake: CheckedContinuation<Void, Never>)?
  private var kicked = false
  @Published private(set) var closingTogether = false
  var canUndo: Bool { together?.contributions.canUndo ?? !undoStack.isEmpty }
  var canRedo: Bool { together?.contributions.canRedo ?? !redoStack.isEmpty }
  private var pending: Task<Void, Never>?
  private let queue = DispatchQueue(label: "Cairn.ink.checkpoints", qos: .userInitiated)
  private var revision = 0

  init(
    disk: VaultDisk, path: String, bytes: Data, document: InkDocument, index: Int,
    draft: Draft? = nil, together: InkTogether? = nil
  ) {
    self.together = together
    self.disk = disk
    self.path = path
    recovered = draft != nil
    checkpointCache = InkCheckpoint(resumed: draft)
    self.original = bytes
    self.base = draft?.base ?? VaultDisk.digest(bytes)
    current = State(document: document, index: index)
    dirty = draft != nil
    status = draft == nil ? "Saved locally" : "Recovered draft · save or discard"
  }

  private func validatedEdit(_ change: (inout State) -> Void) throws -> State {
    var candidate = current
    change(&candidate)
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
    return candidate
  }

  // A box ends a stroke-only preview. Keep it out of the live session until both
  // the checkpoint and the attachment have been installed successfully.
  func installMedia(_ clip: NoteAttachment, makeBox: (String) throws -> InkDocument.Box) throws
    -> String
  {
    guard !saving, together == nil else { throw InkError.unsupported }
    let nextID = UUID()
    var staged: State?
    let asset: String
    do {
      asset = try clip.install(in: disk, beside: path) { embed in
        if current.document.pages.contains(where: { $0.boxes.contains { $0.text == embed } }) {
          try flush()
          return
        }
        let box = try makeBox(embed)
        let candidate = try validatedEdit { $0.page.boxes.append(box) }
        try queue.sync {
          _ = try checkpointCache.protect(
            nextID, disk: disk, path: path, base: base,
            original: original, document: candidate.document)
        }
        staged = candidate
      }
    } catch {
      if staged != nil {
        // Publication failed after the staged draft replaced the previous one.
        if dirty {
          protectedID = nil
          try flush()
        } else {
          try queue.sync { try checkpointCache.clear(disk, path: path) }
        }
      }
      throw error
    }
    if let staged {
      undoStack.append(current)
      if undoStack.count > 50 { undoStack.removeFirst() }
      redoStack.removeAll()
      current = staged
      changed(false, protected: true, id: nextID)
    }
    return asset
  }

  @discardableResult
  func edit(resetCanvas: Bool = false, coalesce: Bool = false, _ change: (inout State) -> Void)
    -> Bool
  {
    guard !saving, !closingTogether else { return false }
    let candidate: State
    do {
      candidate = try validatedEdit(change)
    } catch {
      issue = error.localizedDescription
      return false
    }
    var added: ArraySlice<InkDocument.Stroke> = []
    if let together {
      do {
        try together.contributions.record(
          from: current.document, to: candidate.document, index: current.index)
        added = candidate.document.pages[current.index].strokes
          .dropFirst(current.page.strokes.count)
      } catch {
        issue =
          "Draw together supports new pen and marker strokes. Use Undo to remove your own strokes."
        return false
      }
    } else if !coalesce {
      undoStack.append(current)
    }
    if undoStack.count > 50 { undoStack.removeFirst() }
    redoStack.removeAll()
    current = candidate
    if let together, !added.isEmpty {
      together.presence.share(Array(added), page: current.page.id)
    }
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
    if let together {
      stepTogether(together, redo: false)
      return
    }
    guard !saving, let prior = undoStack.popLast() else { return }
    redoStack.append(current)
    current = prior
    changed(true)
  }

  func redo() {
    if let together {
      stepTogether(together, redo: true)
      return
    }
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

  /// Local edits and incoming drawing installs both invalidate the reader.
  private(set) var edited = false

  @Published var previewStatus = ""
  private var publisher: InkPublisher?
  private var preview: InkPreviewChannel?

  func sharePreview() {
    guard let entry = try? SavedPair.inkConnection(disk.root, path),
      let channel = startPreview(refreshEvery: 128)
    else { return }
    let sender = InkPublisher(channel: channel)
    publisher = sender
    previewStatus = "Connecting preview…"
    sender.start(entry: entry, root: disk.root, path: path, base: base) { [weak self] in
      self?.previewStatus = $0
    }
  }

  private var gestureStart: UUID?
  private var settling: Task<Void, Never>?

  func startPreview(refreshEvery: Int) -> InkPreviewChannel? {
    guard together == nil, !recovered, !dirty, !saving, preview == nil else { return nil }
    let channel = InkPreviewChannel(saved: current.document, base: base, refreshEvery: refreshEvery)
    preview = channel
    return channel
  }

  func beginPreviewGesture() {
    guard preview != nil || together != nil else { return }
    if settling != nil { finishPreviewGesture(cancelled: false) }
    if gestureStart == nil { gestureStart = contentID }
  }

  // PencilKit can deliver its final drawing change after the recognizer ends.
  // Coalesce callbacks from this event without delaying a subsequent gesture.
  func settlePreviewGesture() {
    guard gestureStart != nil else { return }
    settling?.cancel()
    settling = Task { [weak self] in
      await Task.yield()
      guard !Task.isCancelled else { return }
      self?.finishPreviewGesture(cancelled: false)
    }
  }

  func finishPreviewGesture(cancelled: Bool) {
    settling?.cancel()
    settling = nil
    guard let start = gestureStart else { return }
    gestureStart = nil
    if cancelled {
      stopPreview()
    } else if start != contentID {
      preview?.submit(current.document)
    }
  }

  func stopPreview(saved: String? = nil) {
    publisher?.stop(saved: saved)
    publisher = nil
    previewStatus = ""
    settling?.cancel()
    settling = nil
    preview?.finish()
    preview = nil
    gestureStart = nil
  }

  private func changed(_ reset: Bool, protected: Bool = false, id: UUID = UUID()) {
    edited = true
    if gestureStart == nil { preview?.submit(current.document) }
    if reset { canvasRevision = UUID() }
    contentID = id
    dirty = true
    status = "Unsaved"
    if let together {
      previewStatus = together.paused ? "Sharing paused · Local changes" : "Changes pending"
      kickTogether()
    }
    cancel()
    if protected {
      protectedID = contentID
      status = "Draft protected"
      return
    }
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
    if let together {
      return {
        [
          disk, path, checkpointCache, changes = together.contributions,
          initial = together.installed
        ] in
        try checkpointCache.protectTogether(changes, initial: initial, disk: disk, path: path)
      }
    }
    let document = current.document
    return { [disk, path, original, base, checkpointCache, contentID] in
      _ = try checkpointCache.protect(
        contentID, disk: disk, path: path, base: base, original: original, document: document)
    }
  }

  // Enqueue immediately on the same serial queue as save and discard.
  // A later edit wins over stale status updates from this snapshot.
  func flushOnInactive() async {
    guard dirty, !saving, protectedID != contentID || !checkpointCache.isKept(disk, path: path)
    else { return }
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
    guard dirty, !saving, protectedID != contentID || !checkpointCache.isKept(disk, path: path)
    else { return }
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

  /// Call before showing an editor for a resumed draft.
  func adoptDraft() throws {
    guard recovered else { return }
    try queue.sync { try checkpointCache.adopt(disk) }
    protectedID = contentID
  }

  /// Another editor may resume and remove this session's draft from now on.
  func close() { checkpointCache.close() }

  func discard() throws {
    guard together == nil else { throw InkError.unsupported }
    stopPreview()
    cancel()
    try queue.sync { try checkpointCache.clear(disk, path: path) }
    dirty = false
  }

  func save() async throws -> String {
    guard together == nil else { throw InkError.unsupported }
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
    let result: (String, String) = try await withCheckedThrowingContinuation { continuation in
      queue.async { [disk, original, path, base, checkpointCache, contentID] in
        continuation.resume(
          with: Result {
            let data = try checkpointCache.protect(
              contentID, disk: disk, path: path, base: base, original: original, document: document)
            let target = try disk.saveInk(path: path, base: base, bytes: data)
            try checkpointCache.clear(disk, path: path)
            return (target, VaultDisk.digest(data))
          })
      }
    }
    stopPreview(saved: result.0 == path ? result.1 : nil)
    dirty = false
    return result.0
  }
}

/// One explicit, durable session. The ordinary preview publisher never runs
/// alongside it. Only this editor's own additions enter its undo history.
@MainActor final class InkTogether {
  let engine: VaultSync
  var installed: VaultSync.Drawing
  var awaitingCanvas: VaultSync.Drawing?
  var paused = false
  var contributions = InkContributions()
  /// Another participant announced a version this device has not installed.
  var peerCommitted = false
  let generation: UUID

  let presence: InkPresence

  enum JoinError: Error { case readerLoading, vaultBusy }

  /// Let an automatic install and its reader reload finish before capturing
  /// bytes. Reserve the same slot through join so another poll cannot race us.
  static func join(
    root: URL, path: String, entry: SavedPair, storage: URL? = nil,
    timeout: Duration = .seconds(10), loadedBytes: () throws -> Data?
  ) async throws -> InkTogether {
    let generation = SavedPair.generation
    let account = try SyncIdentity.account(root)
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while true {
      try Task.checkCancellation()
      guard generation == SavedPair.generation else { throw CancellationError() }
      let waitingForReader: Bool
      if Library.pollingVaults.contains(account) {
        waitingForReader = false
      } else if let bytes = try loadedBytes() {
        Library.pollingVaults.insert(account)
        defer { Library.pollingVaults.remove(account) }
        try entry.checkFolder(root)
        // A different window may have advanced the cursor while holding sync.lock.
        // Recreate the engine on retry so it reads the committed cursor.
        let engine = try VaultSync(
          root: root, scope: entry.folder, pair: entry.pair, storage: storage,
          expectedIdentity: entry.folderIdentity)
        let relative = entry.folder.isEmpty ? path : String(path.dropFirst(entry.folder.count + 1))
        do {
          let installed = try await engine.joinDrawing(path: relative, bytes: bytes)
          try Task.checkCancellation()
          guard generation == SavedPair.generation else { throw CancellationError() }
          // The index can reload while the network request is suspended.
          if let current = try loadedBytes() {
            guard current == installed.bytes else { throw NoteError.changed }
            return try InkTogether(
              engine: engine, installed: installed, generation: generation, pair: entry.pair)
          }
          waitingForReader = true
        } catch {
          try Task.checkCancellation()
          guard error as? SyncFault == .busy else { throw error }
          waitingForReader = false
        }
      } else {
        waitingForReader = true
      }
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else {
        if waitingForReader { throw JoinError.readerLoading }
        throw SyncFault.busy
      }
      try await Task.sleep(until: min(deadline, .now.advanced(by: .milliseconds(150))), clock: .continuous)
    }
  }

  init(engine: VaultSync, installed: VaultSync.Drawing, generation: UUID, pair: SyncPair) throws {
    presence = try InkPresence(
      pair: pair, file: installed.file,
      name: UserDefaults.standard.string(forKey: "collaborationName") ?? "")
    self.engine = engine
    self.installed = installed
    self.generation = generation
    presence.reconcile(
      current: installed.document, installed: installed.document, version: installed.version)
  }
}

extension InkSession {
  private func stepTogether(_ shared: InkTogether, redo: Bool) {
    guard !saving, !closingTogether, gestureStart == nil else { return }
    var next = shared.contributions
    guard let page = next.step(redo: redo),
      let index = current.document.pages.firstIndex(where: { $0.id == page })
    else { return }
    do {
      let result = try next.applying(to: current.document)
      _ = try writeInk(original: original, edited: result.encoded())
      // An upload may already have captured the previous undo stack. Order
      // this step with its file swap before exposing the new canvas state.
      let protectNow = exchanging || shared.awaitingCanvas != nil
      if protectNow {
        try queue.sync {
          try checkpointCache.protectTogether(
            next, initial: shared.installed, disk: disk, path: path)
        }
      }
      shared.contributions = next
      current = State(document: result, index: index)
      shared.presence.reconcile(
        current: result, installed: shared.installed.document, version: shared.installed.version)
      changed(true, protected: protectNow)
    } catch { issue = error.localizedDescription }
  }

  func exchangeTogether() async throws {
    guard let shared = together, !exchanging, !saving, gestureStart == nil else { return }
    guard shared.generation == SavedPair.generation else { throw SyncFault.historyChanged }
    exchanging = true
    defer { exchanging = false }
    if shared.awaitingCanvas == nil {
      let changes = dirty ? shared.contributions : nil
      if dirty {
        // Protect exactly the revision being published. New input may arrive
        // during encoding and will be rebased after the response.
        let sent = contentID
        let protect = checkpoint()
        if sent != protectedID {
          try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async { done.resume(with: Result { try protect() }) }
          }
          if sent == contentID { protectedID = sent }
        }
        guard shared.generation == SavedPair.generation else { throw SyncFault.historyChanged }
        previewStatus = "Sharing changes…"
      }
      try Task.checkCancellation()
      let peerCommitted = shared.peerCommitted
      shared.peerCommitted = false
      let next: VaultSync.Drawing
      do {
        next = try await shared.engine.exchangeDrawing(
          shared.installed, changes: changes, peerCommitted: peerCommitted
        ) {
          [queue, checkpointCache, disk, path] next, file, bytes in
          try queue.sync {
            try checkpointCache.install(next, file: file, prior: bytes, disk: disk, path: path)
          }
        }
      } catch {
        // Keep the announcement for the retry, which may otherwise skip its pull.
        if peerCommitted { shared.peerCommitted = true }
        throw error
      }
      if next.version == shared.installed.version && changes == nil { return }
      shared.awaitingCanvas = next
    }
    guard let received = shared.awaitingCanvas else { return }

    // Never reset PencilKit underneath an active gesture. The Mac canvas
    // also uses prepareCanvas to reject a reset while the pointer is down.
    while !closingTogether {
      try Task.checkCancellation()
      if gestureStart == nil {
        do {
          try prepareCanvas?()
          break
        } catch is VaultIssue {}
      }
      try await Task.sleep(for: .milliseconds(32))
    }
    defer { if !closingTogether { resumeCanvas?() } }
    let integrated = try shared.contributions.applying(to: received.document)
    let needsRender = integrated != current.document
    let previousIndex = current.index
    cancel()
    if received.bytes != original { edited = true }
    original = received.bytes
    base = VaultDisk.digest(original)
    shared.installed = received
    shared.awaitingCanvas = nil
    current = State(document: integrated, index: previousIndex)
    shared.presence.reconcile(
      current: integrated, installed: received.document, version: received.version)
    if integrated != received.document {
      changed(needsRender)
    } else {
      if needsRender { canvasRevision = UUID() }
      contentID = UUID()
      protectedID = nil
      if dirty { try queue.sync { try checkpointCache.clear(disk, path: path) } }
      dirty = false
      status = "Saved and synced"
      previewStatus = "Drawing together"
    }
  }

  /// Wake the Draw together loop now instead of at its next idle poll.
  func kickTogether() {
    if let nap {
      self.nap = nil
      nap.wake.resume()
    } else {
      kicked = true
    }
  }

  private func endNap(_ id: UUID) {
    guard let nap, nap.id == id else { return }
    self.nap = nil
    nap.wake.resume()
  }

  /// Sleep until the idle poll interval passes, a kick arrives or the task ends.
  private func napTogether(_ duration: Duration) async {
    if kicked {
      kicked = false
      return
    }
    // A replaced loop must never be left suspended.
    if let stale = nap {
      nap = nil
      stale.wake.resume()
    }
    let id = UUID()
    let timer = Task { [weak self] in
      try? await Task.sleep(for: duration)
      self?.endNap(id)
    }
    await withTaskCancellationHandler {
      await withCheckedContinuation { nap = (id, $0) }
    } onCancel: {
      timer.cancel()
    }
    timer.cancel()
  }

  func runTogether() async {
    guard let together else { return }
    together.paused = false
    previewStatus = "Drawing together"
    together.presence.onRemoteCommit = { [weak self, weak together] in
      together?.peerCommitted = true
      self?.kickTogether()
    }
    var retriedBusy = false
    while !Task.isCancelled {
      // Exchanges wait for the pen to lift. Check often so a short pause
      // between strokes is enough, without consuming a pending kick.
      if closingTogether || gestureStart != nil {
        do { try await Task.sleep(for: .milliseconds(closingTogether ? 100 : 32)) } catch { return }
        continue
      }
      do {
        try await exchangeTogether()
        retriedBusy = false
        if !dirty { previewStatus = "Drawing together" }
      } catch SyncFault.busy {
        // A parallel upload won the conditional commit, or another sync holds
        // the vault lock. Retry once at once: the next exchange refreshes and
        // rebases these strokes. Later attempts wait for the idle poll.
        if !retriedBusy { kickTogether() }
        retriedBusy = true
      } catch is VaultSync.DrawingWriteFailure {
        previewStatus = "Local save failed · Retrying"
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
      } catch is URLError {
        previewStatus = "Offline · Retrying"
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
      } catch {
        guard !Task.isCancelled else { return }
        together.paused = true
        previewStatus = "Sharing paused · Close and sync"
        issue = error.localizedDescription
        return
      }
      await napTogether(.milliseconds(450))
    }
  }

  func finishTogether(keepingDraft: Bool = false) async throws {
    guard together != nil, !closingTogether else { throw SyncFault.busy }
    try prepareCanvas?()
    finishPreviewGesture(cancelled: false)
    closingTogether = true
    defer { if !closingTogether { resumeCanvas?() } }
    do {
      while exchanging { try await Task.sleep(for: .milliseconds(30)) }
      if keepingDraft {
        try flush()
        return
      }
      if together?.awaitingCanvas != nil { try await exchangeTogether() }
      if dirty {
        do {
          try await exchangeTogether()
        } catch SyncFault.busy {
          // A save from an outdated version is rejected. The retry pulls first.
          try await exchangeTogether()
        }
      }
      guard !dirty else { throw SyncFault.busy }
    } catch {
      closingTogether = false
      // A failed final exchange can always fall back to a protected draft.
      // Only errors from preparing the canvas require finishing a gesture.
      if !keepingDraft && error is VaultIssue { throw SyncFault.historyChanged }
      throw error
    }
  }
}
