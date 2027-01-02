import SwiftUI
import UniformTypeIdentifiers

enum VaultAction: String, Identifiable {
  case versions = "Local versions"
  case manageVaults = "Manage vaults"
  case agents = "AI Agents"
  case tags = "Tags"
  case mentions = "Unlinked mentions"
  case graph = "Graph"
  case todos = "To-dos"
  case collections = "Canvas and Bases"
  case layouts = "Workspaces"
  case reader = "Reading view"
  case reference = "Choose reference"
  case quick = "Quick switcher"
  case capture = "Capture and attachments"
  case settings = "Settings"
  case note = "New note"
  case folder = "New folder"
  case move = "Rename or move"
  case trash = "Trash"
  case sync = "Private sync"
  case report = "Vault report"
  var id: String { rawValue }
}

@MainActor final class Library: ObservableObject {
  private static let windows = NSHashTable<Library>.weakObjects()
  init() { Self.windows.add(self) }
  func windowAppeared() { Self.windows.add(self) }

  /// Another window shows this note and would keep the older text after a write here.
  func openElsewhere(_ path: String) -> Bool {
    guard let file = root?.appending(path: path) else { return false }
    return Self.windows.allObjects.contains { $0 !== self && $0.shows(file) }
  }

  #if os(macOS)
    static func agentReviewBlocked(_ root: URL, target: String) -> Bool {
      let path = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
      let destination = linkKey(path: root.appending(path: target).resolvingSymlinksInPath().standardizedFileURL.path)
      return windows.allObjects.contains { window in
        guard let base = window.root else { return false }
        let other = base.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        if window.locked || window.dirty {
          return path.starts(with: other) || other.starts(with: path)
        }
        return window.index.drafts.contains { draft in
          linkKey(path: base.appending(path: draft.path).resolvingSymlinksInPath().standardizedFileURL.path) == destination
        }
      }
    }

    func reloadAgentChange(_ root: URL, path: String) {
      let changed = root.appending(path: path).resolvingSymlinksInPath().standardizedFileURL.pathComponents
      for window in Self.windows.allObjects {
        guard let base = window.root,
          changed.starts(with: base.resolvingSymlinksInPath().standardizedFileURL.pathComponents)
        else { continue }
        window.open(base, select: window === self ? path : window.selection, liveSync: window !== self)
      }
    }

    /// Before the app exits, save every window's latest edit, or keep it as a draft.
    static func autosaveAllWindows() {
      for window in windows.allObjects { window.autosave() }
    }
  #endif
  /// The open note is this file, perhaps through another vault that contains it.
  func shows(_ file: URL) -> Bool {
    guard let root, let selection else { return false }
    return root.appending(path: selection).resolvingSymlinksInPath() == file.resolvingSymlinksInPath()
  }

  @Published var capture = CaptureSettings() {
    didSet {
      templates = capture.templates(in: index.paths)
      if !search.isEmpty { scheduleSearch() }
    }
  }
  private(set) var templates: [String] = []
  @Published var index = VaultIndex() {
    didSet {
      indexRevision &+= 1
      if !search.isEmpty { scheduleSearch() }
    }
  }
  private(set) var indexRevision = 0
  private(set) var currentPath: String?
  @Published var root: URL? {
    didSet { if root != oldValue { currentPath = root.map(RecentVault.path) } }
  }
  @Published var trail = NavigationTrail()
  @Published var tabs: [String] = []
  @Published var reference: String?
  @Published private(set) var selection: String? {
    didSet {
      if oldValue != selection {
        newDrawing = nil
        inkJump = nil
        markerJump = nil
        incomingNote = nil
        renamedNote = nil
      }
      trackTab(selection)
    }
  }
  @Published var search = "" {
    didSet { if search != oldValue { scheduleSearch() } }
  }
  // Sidebar results for `searchedQuery`, computed off the main actor after a
  // short pause and again whenever the index changes (#124).
  @Published private(set) var searchResults: [String] = []
  @Published private(set) var searchPage = SearchPage()
  @Published private(set) var searchedQuery = ""
  private var searchTask: Task<Void, Never>?
  private static let searchDelay = Duration.milliseconds(150)

  private func scheduleSearch() {
    searchTask?.cancel()
    guard !search.isEmpty else {
      searchTask = nil
      searchResults = []
      searchPage = SearchPage()
      searchedQuery = ""
      return
    }
    searchTask = Task { [weak self] in
      do { try await Task.sleep(for: Self.searchDelay) } catch { return }
      guard let self else { return }
      let query = self.search
      let revision = self.indexRevision
      let snapshot = self.index
      let exclusions = self.capture.excludedPaths
      let worker = Task.detached(priority: .userInitiated) {
        snapshot.searchPage(query, excluding: exclusions)
      }
      let results = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard !Task.isCancelled, self.search == query, self.indexRevision == revision else { return }
      self.searchPage = results
      self.searchResults = results.paths
      self.searchedQuery = query
    }
  }
  @Published var dirty = false {
    didSet { if !dirty { activeDraft = nil; rebaseRetry?.cancel(); rebaseRetry = nil } }
  }
  private struct PendingEdit {
    let pipeline: DraftPipeline
    let disk: VaultDisk
    let path: String
    let original: Data
    let text: String
    let canRebase: () -> Bool
    let completion: (Data?, [NoteLink], String) -> Void
  }
  // Only rebase an editor buffer across the exact replacement made by sync.
  var incomingNote: (path: String, before: Data, after: Data)?
  var installingRename: String?
  var renamedNote: (from: String, to: String)?
  private var rebaseRetry: Task<Void, Never>?
  private var activeDraft: PendingEdit?
  /// The window's editor, so leaving a note commits an open input-method composition first.
  weak var composer: EditorSession?
  private(set) var resumeLiveSyncAt = ContinuousClock.now

  var draftText: String? {
    activeDraft?.text ?? index.drafts.first { $0.path == selection }?.body
  }

  func stageDraft(
    _ pipeline: DraftPipeline, disk: VaultDisk, path: String, original: Data, text: String,
    canRebase: @escaping () -> Bool = { true },
    completion: @escaping (Data?, [NoteLink], String) -> Void
  ) {
    rebaseRetry?.cancel()
    rebaseRetry = nil
    resumeLiveSyncAt = .now.advanced(by: .seconds(5))
    activeDraft = PendingEdit(
      pipeline: pipeline, disk: disk, path: path, original: original, text: text,
      canRebase: canRebase, completion: completion)
    // Publishing an unchanged value still re-renders every observer on each keystroke.
    if !dirty { dirty = true }
    pipeline.schedule(disk: disk, path: path, original: original, text: text) { [weak self] in
      self?.autosave(commit: false)
    }
  }

  // Navigation and scene changes must finish the latest edit before replacing the editor.
  // They also commit text an input method is still composing, which is not staged until then.
  // A typing pause (`commit: false`) leaves the composition alone and saves the text before it.
  @discardableResult
  func autosave(commit: Bool = true) -> Bool {
    if commit { composer?.commitComposition() }
    guard let edit = activeDraft else { return true }
    var data = Data(edit.text.utf8)
    var text = edit.text
    var historyAvailable = true
    let destination = renamedNote.flatMap { $0.from == edit.path ? $0.to : nil } ?? edit.path
    do {
      if installingRename == edit.path {
        // Keep the editor live while the old and new paths are exchanged.
        try edit.pipeline.flush()
        return false
      }
      let file = try edit.disk.file(destination)
      do {
        if data == edit.original {
          // Undo can restore the old buffer while the file has changed elsewhere.
          guard try file.read() == data else { throw NoteError.changed }
        } else {
          historyAvailable = try edit.pipeline.saveWithHistory(
            edit.disk, path: destination, data: data, expecting: edit.original)
        }
      } catch NoteError.changed {
        guard let incomingNote, incomingNote.path == edit.path,
          incomingNote.before == edit.original, try file.read() == incomingNote.after,
          let base = String(data: edit.original, encoding: .utf8),
          let remote = String(data: incomingNote.after, encoding: .utf8)
        else { throw NoteError.changed }
        guard edit.canRebase() else {
          try edit.pipeline.flush()
          if rebaseRetry == nil {
            rebaseRetry = Task { [weak self] in
              while !edit.canRebase() {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
              }
              guard !Task.isCancelled else { return }
              self?.rebaseRetry = nil
              self?.autosave(commit: false)
            }
          }
          return false
        }
        guard let merged = mergeMarkdown(base: base, local: text, remote: remote)
        else { throw NoteError.changed }
        data = Data(merged.utf8)
        historyAvailable = try edit.pipeline.saveWithHistory(
          edit.disk, path: destination, data: data, expecting: incomingNote.after)
        text = merged
      }
    } catch {
      let reason = error.localizedDescription
      let links = noteLinks(source: edit.text)
      do {
        try edit.pipeline.flush()
        let draft = VaultDisk.draft(
          edit.text, path: edit.path, original: edit.original, session: edit.pipeline.session)
        if case NoteError.changed = error, !index.drafts.contains(where: { $0.path == draft.path })
        {
          self.error =
            "“" + edit.path + "” changed outside Cairn. Your draft is safe. "
            + "Choose Save to keep a separate copy or Discard changes to load the version on disk."
        }
        index.drafts.removeAll { $0.path == draft.path }
        index.drafts.append(draft)
        edit.completion(nil, links, "Draft kept · " + reason)
        return true
      } catch {
        edit.completion(nil, links, "Autosave and draft recovery failed")
        self.error =
          "Could not save “" + edit.path + "”. " + reason
          + " Draft recovery failed. " + error.localizedDescription
        return false
      }
    }
    dirty = false
    if incomingNote?.path == edit.path && incomingNote?.before != data {
      incomingNote = nil
    }
    if destination != edit.path { index.drafts.removeAll { $0.path == edit.path } }
    saved(path: destination, body: text)
    var status = historyAvailable ? "Saved locally" : "Saved · local history unavailable"
    do { try edit.pipeline.clear(disk: edit.disk, path: edit.path) } catch {
      status = "Saved · could not clear recovery draft · " + error.localizedDescription
    }
    edit.completion(data, index.links[destination] ?? [], status)
    return true
  }

  @discardableResult
  func select(_ path: String?, fragment: String? = nil) -> Bool {
    guard !locked else { return false }
    let source = selection
    if source != path {
      guard autosave() else { return false }
      dirty = false
      selection = path
    }
    trail.visit(path.map { Visit(path: $0, fragment: fragment) })
    anchor = fragment
    if let path, VaultIndex.isInk(path) {
      anchor = nil
      inkJump = InkJump(fragment: fragment, source: source == path ? inkJump?.source : source)
    }
    return true
  }

  /// The window is closing. Save or keep the latest edit, then drop it: its
  /// completion refers back to this library and the editor, and would keep both
  /// alive (and agent reviews blocked) after the window has gone.
  func windowClosed() {
    if autosave() {
      activeDraft = nil
      rebaseRetry?.cancel()
      rebaseRetry = nil
    }
    composer = nil
    Self.windows.remove(self)
  }

  @Published var loading = false
  @Published var error: String?
  @Published var action: VaultAction?
  @Published var noteSheetOpen = false

  func navigationShortcut(_ action: () -> Void) {
    guard root != nil, self.action == nil, !noteSheetOpen, !busy, !loading else { return }
    action()
  }
  @Published var revision = UUID()
  private(set) var editorRevision = UUID()
  @Published var anchor: String?
  @Published var inkJump: InkJump?
  /// A to-do whose marker the editor should reveal once.
  @Published var markerJump: Todo?
  var newDrawing: String?
  var syncGeneration = UUID()
  weak var liveSession: LiveSync?
  @Published var liveRevision = UUID()
  @Published var inkSyncRequest = UUID()
  static var pollingVaults = Set<String>()
  // A window retains the moves since its last reload. The shared tip never
  // retains older snapshots, so catching up or closing releases the backlog.
  fileprivate final class InstalledSnapshot {
    let moves: [String: String]
    /// Paths whose contents this install replaced, added or removed.
    let written: Set<String>
    var next: InstalledSnapshot?
    init(moves: [String: String] = [:], written: Set<String> = []) {
      self.moves = moves
      self.written = written
    }

    /// Whether an install after this one wrote `path`.
    func laterInstallWrote(_ path: String) -> Bool {
      var step = next
      while let current = step {
        if current.written.contains(path) { return true }
        step = current.next
      }
      return false
    }

    // Stop at the snapshot captured before the scan, even if another install
    // has since been appended. A different vault identity has no shared chain.
    func follow(_ path: String, from previous: InstalledSnapshot?) -> String {
      guard previous !== self else { return path }
      var result = path
      var step = previous == nil ? self : previous?.next
      while let current = step {
        result = current.moves[result] ?? result
        if current === self { return result }
        step = current.next
      }
      return path
    }
  }
  private static var installs: [String: InstalledSnapshot] = [:]
  @Published private(set) var syncIndexRevision = UUID()
  private var indexedInstall: InstalledSnapshot?

  private static func currentInstall(_ account: String) -> InstalledSnapshot {
    if let current = installs[account] { return current }
    let initial = InstalledSnapshot()
    installs[account] = initial
    return initial
  }

  func didInstallSync(_ url: URL, folder: String, preview: SyncPreview, applied: SyncPlan) {
    let moves = Self.saveSyncedPaths(url, folder: folder, preview: preview, applied: applied)
    guard let id = try? SyncIdentity.account(url) else { return }
    let prefix = folder.isEmpty ? "" : folder + "/"
    let output = applied.output
    let written = Set(applied.local.keys).union(output.keys)
      .filter { applied.local[$0] != output[$0] }.map { prefix + $0 }
    Self.publishMoves(moves, written: Set(written), account: id)
  }

  /// Point bookmarks, to-do sources and the daily template at renamed notes.
  @discardableResult
  static func saveSyncedPaths(
    _ url: URL, folder: String, preview: SyncPreview, applied: SyncPlan
  ) -> [String: String] {
    // Conflict choices keep the preview target. Restoring a revision creates a new one.
    let prefix = folder.isEmpty ? "" : folder + "/"
    var moves: [String: String] = [:]
    if applied.target == preview.plan.target, !preview.moves.isEmpty {
      let destinations = Dictionary(uniqueKeysWithValues: applied.result.map { ($0.fileID, $0.path) })
      for (source, destination) in preview.moves {
        let from = prefix + source
        let to = prefix + destination
        // Only a matching file ID proves we installed a rename from this path.
        // Recovery can include an unrelated new file under the old name.
        if applied.localIDs?[source].flatMap({ destinations[$0] }) != destination {
          if linkKey(path: from) == linkKey(path: to) {
            // On case-insensitive volumes both spellings resolve to the same file.
            guard !VaultIndex.storedExactly(from, root: url),
              VaultIndex.storedExactly(to, root: url) else { continue }
          } else {
            guard !FileManager.default.fileExists(atPath: url.appending(path: from).path),
              FileManager.default.fileExists(atPath: url.appending(path: to).path) else { continue }
          }
        }
        moves[from] = to
      }
    }
    if applied.target == preview.plan.target {
      let renamed = preview.plan.deviceMoves.map { (prefix + $0.key, prefix + $0.value) }
      WorkspaceSettings.synced(
        Dictionary(uniqueKeysWithValues: renamed), template: moves, install: applied.target,
        folder: folder, root: url)
    }
    return moves
  }

  private static func publishMoves(
    _ moves: [String: String], written: Set<String> = [], account: String
  ) {
    let installed = InstalledSnapshot(
      moves: moves, written: written.union(moves.keys).union(moves.values))
    currentInstall(account).next = installed
    installs[account] = installed
  }

  func needsSyncReload(_ id: String) -> Bool { indexedInstall !== Self.installs[id] }

  /// The installs this vault had received when a coediting session looked up its base.
  @MainActor final class LiveEditorGate {
    fileprivate let account: String
    fileprivate let path: String
    fileprivate let anchor: InstalledSnapshot
    fileprivate var checked: InstalledSnapshot?
    fileprivate var started = false
    fileprivate init(account: String, path: String, anchor: InstalledSnapshot) {
      self.account = account
      self.path = path
      self.anchor = anchor
    }
  }

  /// Create before reading the session's base, so a later install is noticed.
  func liveEditorGate(account: String, path: String) -> LiveEditorGate {
    LiveEditorGate(account: account, path: path, anchor: Self.currentInstall(account))
  }

  /// Reconcile the editor's text with `live`. Returns nil while sync is replacing
  /// the note or the editor still shows text from before a replacement, which
  /// would otherwise be published as an edit undoing it (#230). Throws
  /// `SyncFault.busy` when an install has superseded the session's base.
  func reconcile(
    _ live: LiveSync, gate: LiveEditorGate, text: String, selection: NSRange, original: Data
  ) throws -> (String, NSRange)? {
    guard let root, !VaultReservation.isHeld(gate.account) else { return nil }
    let current = Self.currentInstall(gate.account)
    if gate.checked !== current {
      if gate.anchor.laterInstallWrote(gate.path) { throw SyncFault.busy }
      gate.checked = current
    }
    if !gate.started, !live.isInstalled(original) {
      // Saved local edits differ from the base too. Only text read from a file
      // that has since changed is stale.
      let file = NoteFile(root: root, url: root.appending(path: gate.path))
      guard (try? file.read()) == original else { return nil }
    }
    let result = try live.reconcile(text, selection: selection, disk: original)
    gate.started = true
    return result
  }

  // Completed checks belong to a connection. A different folder in the
  // same vault can still be local-only or waiting for its first check.
  var automaticSyncWarnings: [String: String] = [:]
  @Published var automaticSyncResults: [String: String] = [:]

  func automaticSyncFolder(for path: String) -> String? {
    automaticSyncResults.keys.first { $0.isEmpty || path.hasPrefix($0 + "/") }
  }

  @Published var syncMessage: String?
  @Published var syncProgress: Double?
  @Published var syncNeedsAttention = false
  @Published var busy = false
  @Published var recording = false
  var locked: Bool {
    recording || busy || loading || (noteSheetOpen && selection.map(VaultIndex.isInk) == true)
  }
  let demo = URL.applicationSupportDirectory.appending(path: "Trail journal")
  private var scope: URL?
  deinit { scope?.stopAccessingSecurityScopedResource() }

  func open(
    _ url: URL, select preferred: String? = nil, report: Bool = false, liveSync: Bool = false,
    editNewDrawing: Bool = false, preserveDrawingContext: Bool = false,
    onFailure: ((Error) -> Void)? = nil, onOpened: (() async -> Void)? = nil
  ) {
    guard !locked, autosave() else { return }
    loading = true
    let scoped = url.startAccessingSecurityScopedResource()
    let isDemo = url == demo
    let account = try? SyncIdentity.account(url)
    Task {
      defer {
        loading = false
        if root == nil && !isDemo { open(demo) }
      }
      do {
        let reservation = account.map { VaultReservation($0) }
        await reservation?.acquire()
        defer { reservation?.release() }
        let install = account.map { Self.currentInstall($0) }
        let prior = root == url ? index : nil
        let result = try await Task.detached(priority: .userInitiated) {
          if isDemo && !FileManager.default.fileExists(atPath: url.path) {
            guard let resources = Bundle.main.resourceURL else {
              throw VaultIssue("The sample vault is missing from this copy of Cairn.")
            }
            try FileManager.default.createDirectory(
              at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: resources.appending(path: "Vault"), to: url)
          }
          let disk = VaultDisk(root: url)
          disk.sweepTemporaries()
          disk.protectExistingState()
          var syncWarning: String?
          if isDemo {
            do {
              let store = SampleStore(
                file: try disk.file("Welcome.md"),
                state: url.deletingLastPathComponent().appending(path: "Welcome.yrs"))
              try store.resume()
            } catch { syncWarning = "Sample sync pending · " + error.localizedDescription }
          }
          var result = try VaultIndex(disk, reusing: prior)
          if let syncWarning { result.warnings.append(syncWarning) }
          return result
        }.value
        scope?.stopAccessingSecurityScopedResource()
        scope = scoped ? url : nil
        let previous = indexedInstall
        let preferred = root == url && preferred == selection
          ? preferred.map { install?.follow($0, from: previous) ?? $0 } : preferred
        if root != url {
          incomingNote = nil
          renamedNote = nil
          automaticSyncResults.removeAll()
          automaticSyncWarnings.removeAll()
          syncProgress = nil
          syncMessage = nil
          syncNeedsAttention = false
          tabs = []
          trail = NavigationTrail()
          reference = nil
        } else {
          let documents = Set(result.documents)
          func follow(_ path: String) -> String { install?.follow(path, from: previous) ?? path }
          trail.remap(follow, valid: documents)
          tabs = tabs.map(follow).filter(documents.contains)
          reference = reference.map(follow).flatMap { documents.contains($0) ? $0 : nil }
        }
        // A live update to another file should leave the native editor and undo stack intact.
        if liveSync, root == url, let path = selection, path == preferred,
          let before = index.text[path], let after = result.text[path],
          before.utf8.elementsEqual(after.utf8), !result.drafts.contains(where: { $0.path == path })
        {
          indexedInstall = install
          index = result
          capture = CaptureSettings.load(url)
          revision = UUID()
          return
        }
        let chosen = [preferred, result.restored.first, "Welcome.md", result.documents.first]
          .compactMap { $0 }.first(where: result.documents.contains)
        // Keep the open editor, with its undo history and scroll position, when
        // the reload leaves its note untouched (#125).
        let keepEditor =
          root == url && !dirty && chosen != nil && chosen == selection
          && chosen.map { path in
            guard !VaultIndex.isInk(path), let before = index.text[path], let after = result.text[path]
            else { return false }
            return before.utf8.elementsEqual(after.utf8)
              && !index.drafts.contains { $0.path == path } && !result.drafts.contains { $0.path == path }
          } == true
        let keepDrawing = preserveDrawingContext && root == url && chosen == selection
          && chosen == preferred && chosen.map(VaultIndex.isInk) == true
        if !keepEditor {
          editorRevision = UUID()
          // The new editor loads from disk, so there is nothing left to rebase.
          incomingNote = nil
        }
        dirty = false
        root = url
        indexedInstall = install
        index = result
        capture = CaptureSettings.load(url)
        if !keepDrawing {
          search = ""
          inkJump = nil
        }
        trail.reconcile(chosen)
        anchor = keepEditor ? nil : trail.current?.fragment
        selection = chosen
        newDrawing = editNewDrawing && selection == preferred ? preferred : nil
        revision = UUID()
        reservation?.release()
        await onOpened?()
        if report { action = .report }
      } catch {
        if scoped { url.stopAccessingSecurityScopedResource() }
        if let onFailure {
          onFailure(error)
        } else {
          self.error = error.localizedDescription
        }
      }
    }
  }

  // Build the incoming index without entering the loading state. A new edit,
  // navigation, or install during the scan takes precedence over this result.
  func refreshSyncIndex(_ vault: URL, account: String, alreadyPolling: Bool = false) async throws {
    // Hold the install slot until publication, including reloads started by another window.
    guard alreadyPolling || Self.pollingVaults.insert(account).inserted else { return }
    defer { if !alreadyPolling { Self.pollingVaults.remove(account) } }
    guard canSync(vault) else { return }
    let install = Self.currentInstall(account)
    let priorRevision = revision
    let generation = syncGeneration
    let before = selection
    let prior = index
    let result = try await Task.detached(priority: .utility) {
      try VaultIndex(VaultDisk(root: vault), recoverDrafts: false, reusing: prior)
    }.value
    guard canSync(vault), selection == before, generation == syncGeneration, revision == priorRevision,
      !VaultReservation.isHeld(account), install === Self.installs[account] else { return }
    let previous = indexedInstall
    func follow(_ path: String) -> String { install.follow(path, from: previous) }
    let documents = Set(result.documents)
    trail.remap(follow, valid: documents)
    tabs = tabs.map(follow).filter(documents.contains)
    reference = reference.map(follow).flatMap { documents.contains($0) ? $0 : nil }
    index = result
    capture = CaptureSettings.load(vault)
    indexedInstall = install
    if let before {
      let path = follow(before)
      selection = documents.contains(path) ? path : result.documents.first
      // InkReader reloads on syncIndexRevision while retaining its viewport.
    } else {
      selection = result.documents.first
    }
    trail.reconcile(selection)
    if before != selection { anchor = trail.current?.fragment }
    revision = UUID()
    syncIndexRevision = UUID()
  }

  /// What a create action added, so the index can be updated without a rebuild (#125).
  enum Created: Sendable {
    case note(String, body: String)
    case folder(String)
    /// The stored name differs from the request; only a rebuild sees it.
    case rescan(select: String?)
  }

  func create(_ work: @escaping @Sendable (VaultDisk) throws -> Created) {
    guard let root, !locked, autosave() else { return }
    busy = true
    let snapshot = index
    let before = indexRevision
    Task {
      do {
        // Relinking a large vault takes a moment, so update a copy off the main actor.
        let (created, updated) = try await Task.detached(priority: .userInitiated) {
          let created = try work(VaultDisk(root: root))
          var updated = snapshot
          switch created {
          case .note(let path, let body): updated.addNote(path, body: body)
          case .folder(let path): updated.addFolder(path)
          case .rescan: break
          }
          return (created, updated)
        }.value
        busy = false
        action = nil
        syncGeneration = UUID()
        guard self.root == root else { return }
        switch created {
        case .note(let path, _) where indexRevision == before:
          index = updated
          templates = capture.templates(in: index.paths)
          revision = UUID()
          navigate(path)
        case .folder where indexRevision == before:
          index = updated
          revision = UUID()
        case .note(let path, _), .rescan(let path?):
          // The index changed meanwhile, or the volume stored another spelling.
          open(root, select: path)
        case .folder, .rescan:
          open(root, select: selection)
        }
      } catch {
        busy = false
        self.error = error.localizedDescription
      }
    }
  }

  func refreshExternalChanges(_ disk: VaultDisk) async throws {
    guard root == disk.root, !locked, !dirty, action == nil, !noteSheetOpen else { return }
    // Sessions can be created, adopted or discarded without changing a vault file.
    if !index.drafts.isEmpty || !index.draftsUnchanged(in: disk.root) {
      let before = indexRevision
      let updated = await Task.detached(priority: .utility) { [index] in
        var copy = index
        copy.reconcileDrafts(disk)
        return copy
      }.value
      guard root == disk.root, before == indexRevision, !locked, !dirty, action == nil,
        !noteSheetOpen else { return }
      if updated.drafts != index.drafts || updated.drafts.isEmpty { index = updated }
    }
    let account = try SyncIdentity.account(disk.root)
    guard canSync(disk.root), !Self.pollingVaults.contains(account) else { return }
    if needsSyncReload(account) {
      try await refreshSyncIndex(disk.root, account: account)
      return
    }
    let generation = syncGeneration
    let before = indexRevision
    let snapshot = index
    let selected = selection
    let change = try await Task.detached(priority: .utility) {
      try snapshot.changes(in: disk)
    }.value
    func stillCurrent() -> Bool {
      !Self.pollingVaults.contains(account) && !VaultReservation.isHeld(account) && !needsSyncReload(account)
        && canSync(disk.root) && generation == syncGeneration && before == indexRevision
        && selected == selection && composer?.liveComposing != true
    }
    guard stillCurrent() else { return }
    switch change {
    case .unchanged: return
    case .rebuild:
      // Refresh without taking the editor offline or publishing another window's drafts.
      let result = try await Task.detached(priority: .utility) {
        try VaultIndex(disk, recoverDrafts: false, reusing: snapshot)
      }.value
      guard stillCurrent() else { return }
      let documents = Set(result.documents)
      index = result
      templates = capture.templates(in: index.paths)
      // Swift considers canonically equivalent names equal, even when the
      // filesystem requires the exact spelling returned by the new scan.
      func storedPath(_ path: String) -> String? {
        documents.firstIndex(of: path).map { documents[$0] }
      }
      trail.remap({ storedPath($0) ?? $0 }, valid: documents)
      tabs = tabs.compactMap(storedPath)
      reference = reference.flatMap(storedPath)
      if let selected {
        if let stored = storedPath(selected) {
          if !stored.utf8.elementsEqual(selected.utf8) {
            editorRevision = UUID()
            selection = stored
          }
        } else {
          selection = result.documents.first
        }
      }
      trail.reconcile(selection)
      if selected != selection { anchor = trail.current?.fragment }
    case .notes(let updated, let contentChanged):
      index = updated
      if !contentChanged { return }
    }
    revision = UUID()
    syncGeneration = UUID()
    syncIndexRevision = UUID()
  }

  func addRecoveredNote(_ path: String, body: String) {
    index.addNote(path, body: body)
    templates = capture.templates(in: index.paths)
  }

  func saved(path: String, body: String) {
    syncGeneration = UUID()
    if let folder = automaticSyncFolder(for: path) {
      automaticSyncResults[folder] = "Saved locally · awaiting sync"
    }
    index.saved(path: path, body: body)
    index.drafts.removeAll { $0.path == path }
  }

  func openDraft(_ path: String) {
    if path.lowercased().hasSuffix(".canvas") { action = .collections; return }
    guard !VaultIndex.isInk(path), index.text[path] == nil else {
      navigate(path)
      return
    }
    // The original can disappear or become unreadable between index refreshes.
    // Recover the latest checkpoint when its owner opens the draft.
    perform { disk in
      var warnings: [String] = []
      guard let draft = disk.drafts(warnings: &warnings).first(where: { $0.path == path })
      else { throw NoteError.unavailable }
      return try disk.recover(draft)
    }
  }

  nonisolated static func createdNote(_ path: String, disk: VaultDisk) throws -> Created {
    guard let stored = VaultIndex.storedPath(path, root: disk.root) else { return .rescan(select: path) }
    guard stored.utf8.elementsEqual(path.utf8) else { return .rescan(select: stored) }
    guard let body = String(data: try disk.file(path).read(), encoding: .utf8) else {
      throw NoteError.invalidText
    }
    return .note(path, body: body)
  }

  func navigate(_ path: String, fragment: String? = nil) {
    guard select(path, fragment: fragment) else { return }
    search = ""
  }

  /// With `editNewDrawing`, the created drawing opens in edit mode, and only if `work` succeeds.
  func perform(
    moving plan: MovePlan? = nil, editNewDrawing: Bool = false,
    _ work: @escaping @Sendable (VaultDisk) throws -> String?
  ) {
    newDrawing = nil
    guard let root, !locked, autosave() else { return }
    busy = true
    Task {
      do {
        // Other windows must see the local move before an outgoing sync can report it.
        let account = plan == nil ? nil : try? SyncIdentity.account(root)
        let reservation = account.map { VaultReservation($0) }
        await reservation?.acquire()
        defer { reservation?.release() }
        let next = try await Task.detached(priority: .userInitiated) {
          try work(VaultDisk(root: root))
        }.value
        busy = false
        action = nil
        if let plan {
          if let account {
            Self.publishMoves([plan.from: plan.to], account: account)
          } else {
            trail.remap { $0 == plan.from ? plan.to : $0 }
            tabs = tabs.map { $0 == plan.from ? plan.to : $0 }
            if reference == plan.from { reference = plan.to }
          }
          WorkspaceSettings.moved(plan, root: root)
        }
        syncGeneration = UUID()
        open(root, select: next, editNewDrawing: editNewDrawing)
      } catch {
        busy = false
        self.error = error.localizedDescription
      }
    }
  }
}

struct Workspace: View {
  @StateObject private var library = Library()
  @StateObject private var sidebarInset = SidebarInset()
  @AppStorage("cairn.theme") private var theme = "System"
  @AppStorage("cairn.editorKeys") private var keys = EditorKeys.initial()
  @ObservedObject private var history = RecentVaults.shared
  @State private var picking = false
  @AppStorage("syncInterval") private var syncInterval = 5
  @AppStorage("backgroundSync") private var backgroundSync = false
  @Environment(\.scenePhase) private var scenePhase
  private var polling: Bool {
    #if os(macOS)
      scenePhase == .active || backgroundSync
    #else
      scenePhase == .active
    #endif
  }
  var body: some View {
    NavigationSplitView {
      ScrollViewReader { proxy in
        List(selection: Binding(get: { library.selection }, set: { library.select($0) })) {
          if library.search.isEmpty {
            if library.root == library.demo, history.entries.isEmpty {
              Section {
                Button("Open your notes folder…", systemImage: "folder.badge.plus") {
                  picking = true
                }
                #if os(macOS)
                  .buttonStyle(.borderless)
                #endif
              } footer: {
                Text("You’re exploring a sample vault. Your notes stay in the folder you choose.")
              }
            }
            if !library.index.drafts.isEmpty {
              Section("Drafts") {
                ForEach(library.index.drafts, id: \.path) { draft in
                  Button {
                    library.openDraft(draft.path)
                  } label: {
                    pathLabel(draft.path, systemImage: "exclamationmark.arrow.circlepath")
                      .foregroundStyle(.orange)
                  }
                  .buttonStyle(.plain)
                }
              }
            }
            Section {
              branch(library.index.tree)
            } header: {
              vaultHeader
            }
          } else {
            let results = library.searchResults
            let pending = library.searchedQuery != library.search
            Section(
              pending && results.isEmpty
                ? "Searching…" : results.isEmpty ? "No matches" : "\(results.count) matches"
            ) {
              if !pending, let issue = library.searchPage.issue {
                Text(issue).foregroundStyle(.secondary)
              }
              ForEach(results, id: \.self) { path in
                NavigationLink(value: path) {
                  VStack(alignment: .leading) {
                    pathLabel(path, systemImage: VaultIndex.icon(path))
                    if let excerpt = library.searchPage.contexts[path] {
                      Text(verbatim: excerpt).font(.caption).foregroundStyle(.secondary).lineLimit(
                        2)
                    }
                  }
                }
              }
            }
          }
        }
        .task(
          id: Reveal(root: library.root, path: library.search.isEmpty ? library.selection : nil)
        ) {
          if expandedRoot != library.root {
            expanded.removeAll()
            expandedRoot = library.root
          }
          guard library.search.isEmpty, let path = library.selection else { return }
          expanded.formUnion(Self.parents(of: path))
          await Task.yield()
          if !Task.isCancelled { proxy.scrollTo(path) }
        }
      }
      .overlay { if library.loading { ProgressView("Opening vault…") } }
      .disabled(library.locked)
      .navigationTitle(library.root?.lastPathComponent ?? "Cairn")
      .navigationSplitViewColumnWidth(min: 240, ideal: 270, max: 400)
      .searchable(
        text: $library.search, placement: .sidebar, prompt: "Search notes, tag:, path:, task:"
      )
      #if os(macOS)
        .safeAreaInset(edge: .bottom, spacing: 0) { sidebarBar }
      #else
        // iOS floats search at the bottom, so vault controls go in the top bar.
        .toolbar {
          ToolbarItemGroup(placement: .topBarTrailing) {
            SteadyMenu(
              state: VaultMenuState(
                root: library.root, current: library.currentPath,
                recent: history.entries, selection: library.selection, locked: library.locked,
                dirty: library.dirty, attention: library.syncNeedsAttention)
            ) {
              Menu {
                vaultMenuItems
              } label: {
                Label("Vault options", systemImage: "folder.badge.gearshape")
              }
              .disabled(library.locked)
            }.equatable()
            newNoteButton
          }
        }
      #endif
    } detail: {
      if let root = library.root, let path = library.selection, library.index.documents.contains(path) {
        NotePanes(library: library, root: root, path: path).environmentObject(sidebarInset)
          #if os(iOS)
            .toolbar {
              if root == library.demo, history.entries.isEmpty, path == "Welcome.md" {
                ToolbarItem(placement: .topBarTrailing) {
                  Button("Open your notes folder", systemImage: "folder.badge.plus") {
                    picking = true
                  }
                  .disabled(library.locked)
                }
              }
            }
          #endif
      } else {
        ContentUnavailableView {
          Label("No note selected", systemImage: "mountain.2")
        } description: {
          Text("Pick a note from the sidebar, or open a folder of Markdown files.")
        } actions: {
          if library.root == nil {
            Button("Open vault…") { picking = true }
          } else {
            Button("New note") { library.action = .note }.disabled(library.locked)
          }
        }
      }
    }
    .background {
      HStack {
        Button("Graph") { library.navigationShortcut { library.action = .graph } }
          .editorShortcut(keys[.graph])
        Button("To-dos") { library.navigationShortcut { library.action = .todos } }
          .editorShortcut(keys[.todos])
        Button("Workspaces") { library.navigationShortcut { library.action = .layouts } }
          .editorShortcut(keys[.layouts])
        Button("Canvas and Bases") { library.navigationShortcut { library.action = .collections } }
          .editorShortcut(keys[.collections])
        Button("Next tab") { library.navigationShortcut { library.cycleTab(1) } }.keyboardShortcut(
          "]", modifiers: [.command, .shift])
        Button("Previous tab") { library.navigationShortcut { library.cycleTab(-1) } }
          .keyboardShortcut(
            "[", modifiers: [.command, .shift])
        Button("Quick switcher") { library.navigationShortcut { library.action = .quick } }
          .keyboardShortcut("o")
        Button("Open today’s note") { library.navigationShortcut { library.openToday() } }
          .keyboardShortcut(
            "d", modifiers: [.command, .shift])
      }
      .disabled(
        library.busy || library.loading || library.root == nil || library.action != nil
          || library.noteSheetOpen
      )
      .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }
    .modifier(OpenNoteHandler(library: library))
    .preferredColorScheme(Theme.scheme(theme))
    .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
      do { library.openFolder(try result.get(), history: history) } catch {
        library.error = error.localizedDescription
      }
    }
    .task(id: scenePhase == .active ? library.root : nil) {
      guard scenePhase == .active, let root = library.root else { return }
      while !Task.isCancelled {
        do {
          try await Task.sleep(for: .seconds(library.index.stamps.count > 3000 ? 15 : 5))
          try await library.refreshExternalChanges(VaultDisk(root: root))
        } catch is CancellationError { return }
        catch { continue } // Retry transient provider failures on the next pass.
      }
    }
    .task(id: polling ? library.root?.absoluteString.appending("/" + String(syncInterval) + library.inkSyncRequest.uuidString) : nil) {
      if polling, let vault = library.root {
        await library.watchShares(vault, interval: .seconds(max(5, syncInterval)))
      }
    }
    .task {
      // App-hosted tests use disposable vaults. Restoring the user's last
      // workspace can block the main actor on a Keychain prompt.
      guard ProcessInfo.processInfo.environment["CAIRN_TEST_PAIR"] == nil else { return }
      library.restoreVault(from: history)
    }
    .onDisappear { library.windowClosed() }
    .onAppear { library.windowAppeared() }
    .sheet(item: $library.action, onDismiss: { prefix = "" }) { action in
      if action == .versions, let root = library.root, let path = library.selection,
        let body = library.index.text[path] {
        NoteHistory(library: library, disk: VaultDisk(root: root), path: path, original: Data(body.utf8))
      } else if action == .manageVaults {
        ManageVaults(history: history, current: library.currentPath) { entry in
          library.reopen(entry, history: history)
        }
      } else if action == .agents, let root = library.root {
        #if os(macOS)
          AgentSettings(library: library, root: root)
        #endif
      } else if action == .graph {
        GraphView(library: library)
      } else if action == .todos, let root = library.root {
        TodosView(library: library, root: root)
      } else if action == .collections, let root = library.root {
        CollectionsView(library: library, root: root)
      } else if action == .layouts, let root = library.root {
        LayoutsView(library: library, root: root)
      } else if action == .reader, let path = library.selection {
        ReadingView(library: library, path: path)
      } else if action == .tags || action == .mentions {
        BrowseNotes(library: library, mentions: action == .mentions)
      } else if action == .quick || action == .reference {
        QuickSwitcher(library: library, reference: action == .reference)
      } else if action == .capture {
        CaptureSheet(library: library, settings: library.capture)
      } else if action == .settings {
        #if os(iOS)
          AppSettingsSheet()
        #endif
      } else if action == .sync, let root = library.root {
        SyncSettings(library: library, root: root)
      } else {
        VaultSheet(
          library: library, action: action, name: action == .move ? library.selection ?? "" : prefix
        )
      }
    }
    .alert(
      "Cairn",
      isPresented: Binding(
        get: { library.error != nil && library.action == nil }, set: { _ in library.error = nil })
    ) {
      Button("OK") {}
    } message: {
      Text(library.error ?? "")
    }
  }
  @State private var prefix = ""
  private struct Reveal: Equatable {
    let root: URL?
    let path: String?
  }
  @State private var expandedRoot: URL?
  @State private var expanded = Set<String>()

  static func parents(of path: String) -> [String] {
    let parts = path.split(separator: "/").dropLast()
    return parts.indices.map { parts[...$0].joined(separator: "/") }
  }

  private func branch(_ nodes: [VaultNode]) -> some View {
    ForEach(nodes) { node in
      if let children = node.children {
        DisclosureGroup(
          isExpanded: Binding(
            get: { expanded.contains(node.id) },
            set: { if $0 { expanded.insert(node.id) } else { expanded.remove(node.id) } }
          )
        ) {
          if expanded.contains(node.id) { AnyView(branch(children)) }
        } label: {
          Label(node.label, systemImage: "folder")
            .contextMenu {
              Button("New note here") {
                library.search = ""
                prefix = node.id + "/"
                library.action = .note
              }
            }
        }
      } else {
        row(node.id, label: node.label).id(node.id)
      }
    }
  }

  func row(_ path: String, label: String) -> some View {
    NavigationLink(value: path) { Label(label, systemImage: VaultIndex.icon(path)) }
  }

  func noteName(_ path: String) -> String {
    ((path as NSString).lastPathComponent as NSString).deletingPathExtension
  }

  /// Note name with its folder underneath, so same-named notes stay distinguishable.
  func pathLabel(_ path: String, systemImage: String) -> some View {
    Label {
      VStack(alignment: .leading, spacing: 1) {
        Text(noteName(path))
        let folder = (path as NSString).deletingLastPathComponent
        if !folder.isEmpty {
          Text(folder).font(.caption).foregroundStyle(.secondary)
        }
      }
    } icon: {
      Image(systemName: systemImage)
    }
  }

  private var vaultHeader: some View {
    HStack(spacing: 6) {
      Text(library.root == library.demo ? "Sample vault" : "Notes")
      Spacer()
      if library.root != nil {
        Text("\(library.index.documents.count)").monospacedDigit()
      }
    }
  }

  private struct VaultMenuState: Equatable {
    let root: URL?
    let current: String?
    let recent: [RecentVault]
    let selection: String?
    let locked: Bool
    let dirty: Bool
    let attention: Bool
  }

  @ViewBuilder private var vaultMenuItems: some View {
    if !history.entries.isEmpty {
      ForEach(history.entries.prefix(10)) { entry in
        Button(
          history.title(for: entry),
          systemImage: library.currentPath == entry.id ? "checkmark" : "folder"
        ) {
          library.reopen(entry, history: history)
        }
        .disabled(library.currentPath == entry.id)
      }
      Divider()
    }
    Button("Manage vaults…", systemImage: "list.bullet") { library.action = .manageVaults }
    Button("Open vault…", systemImage: "folder") { picking = true }
    Button("Sample vault", systemImage: "mountain.2") {
      let requested = ContinuousClock.now
      library.open(library.demo, onOpened: { history.useSampleOnLaunch(requested: requested) })
    }
    Divider()
    #if os(macOS)
      SettingsLink { Label("Settings…", systemImage: "gearshape") }
    #else
      Button("Settings…", systemImage: "gearshape") { library.action = .settings }
    #endif
    if let root = library.root {
      Divider()
      Menu("Go to", systemImage: "arrow.forward.circle") {
        ExploreButtons(library: library, locked: library.locked)
        Button("Browse tags…", systemImage: "tag") { library.action = .tags }
        Button("Quick switcher…", systemImage: "magnifyingglass") { library.action = .quick }
        Button("Open today’s note", systemImage: "calendar") { library.openToday() }
      }
      Button("Capture and attachments…", systemImage: "calendar.badge.clock") {
        library.action = .capture
      }
      Divider()
      #if os(macOS)
        Button("AI Agents…", systemImage: "person.badge.key") { library.action = .agents }
      #endif
      Button("Private sync…", systemImage: "arrow.triangle.2.circlepath") { library.action = .sync }
        .disabled(library.dirty)
      // Keep changing progress text out of open submenus.
      if library.syncNeedsAttention {
        Label("Sync needs attention", systemImage: "exclamationmark.triangle")
      }
      Button("New folder", systemImage: "folder.badge.plus") { library.action = .folder }
      Menu("Maintenance", systemImage: "wrench.and.screwdriver") {
        Button("Refresh", systemImage: "arrow.clockwise") {
          library.open(root, select: library.selection)
        }.keyboardShortcut("r")
        Button("Trash", systemImage: "trash") { library.action = .trash }
        Button("Vault report", systemImage: "info.circle") { library.action = .report }
      }
    }

  }

  private var newNoteButton: some View {
    Button {
      library.action = .note
    } label: {
      Label("New note", systemImage: "square.and.pencil")
    }
    .keyboardShortcut("n")
    .disabled(library.locked || library.root == nil)
    .help("New note (⌘N)")
  }

  /// Mac: vault actions live at the foot of the sidebar so they stay visible at any
  /// sidebar width instead of collapsing into the toolbar overflow.
  private var sidebarBar: some View {
    VStack(spacing: 0) {
      // On macOS 26 the sidebar is a rounded floating panel, so an edge-to-edge
      // divider and the bar material run into its curved corners.
      Divider().padding(.horizontal, BottomBar.floatingSidebar ? 12 : 0)
      HStack(spacing: 4) {
        Menu {
          vaultMenuItems
        } label: {
          Label {
            Text(library.root?.lastPathComponent ?? "Open a vault")
              .lineLimit(1).truncationMode(.tail)
          } icon: {
            Image(systemName: "mountain.2.fill").foregroundStyle(.tint)
          }
          .font(.callout.weight(.medium))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .help("Vault options")
        .frame(maxWidth: .infinity, alignment: .leading)
        // The button keeps its space; the vault name truncates instead.
        newNoteButton.buttonStyle(.borderless).labelStyle(.iconOnly)
          .layoutPriority(1)
      }
      .padding(.horizontal, 12)
      .frame(minHeight: BottomBar.height)
    }
    .background(BottomBar.floatingSidebar ? AnyShapeStyle(.clear) : AnyShapeStyle(.bar))
    #if os(macOS)
      .background(WindowBottomGap { sidebarInset.bottom = $0 })
    #endif
    .disabled(library.locked)
  }
}

/// Shared metrics so the sidebar's vault bar and the editor's status bar line up
/// across the whole window.
enum BottomBar {
  static let height: CGFloat = 30
  /// macOS 26 draws the sidebar as a rounded panel floating inside the window.
  static let floatingSidebar: Bool = {
    #if os(macOS)
      if #available(macOS 26, *) { return true }
    #endif
    return false
  }()
}

/// How far the sidebar's vault bar sits above the window's bottom edge. The editor's
/// status bar pads by the same amount so both rows share a centre line.
final class SidebarInset: ObservableObject {
  @Published var bottom: CGFloat = 0
}

#if os(macOS)
  /// Reports the distance from this view's bottom edge to its window's bottom edge,
  /// read from AppKit because SwiftUI's coordinate spaces stop at each split column.
  struct WindowBottomGap: NSViewRepresentable {
    let report: (CGFloat) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.report = report }

    final class Probe: NSView {
      var report: ((CGFloat) -> Void)?
      private var last: CGFloat?

      override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        measure()
      }
      override func layout() {
        super.layout()
        measure()
      }
      override func setFrameOrigin(_ origin: NSPoint) {
        super.setFrameOrigin(origin)
        measure()
      }
      // A collapsed sidebar stays in the window but hidden; report no gap then.
      override func viewDidHide() {
        super.viewDidHide()
        measure()
      }
      override func viewDidUnhide() {
        super.viewDidUnhide()
        measure()
      }

      private func measure() {
        publish(gap())
        // Sidebar show/hide animates an ancestor, which never moves this view's own
        // frame, so read again once the animation has settled.
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(settle), object: nil)
        perform(#selector(settle), with: nil, afterDelay: 0.5)
      }

      @objc private func settle() { publish(gap()) }

      private func gap() -> CGFloat {
        let visible = window != nil && !isHiddenOrHasHiddenAncestor
        return visible ? max(0, convert(bounds, to: nil).minY.rounded()) : 0
      }

      private func publish(_ gap: CGFloat) {
        guard gap != last else { return }
        last = gap
        // Publishing during a layout pass would modify state mid-update.
        DispatchQueue.main.async { [report] in report?(gap) }
      }
    }
  }
#endif

struct VaultSheet: View {
  @ObservedObject var library: Library
  let action: VaultAction
  @State var name: String
  @State private var handwritten = false
  @State private var template = ""
  @State private var paper = InkDocument.Paper.blank
  @State private var infiniteCanvas = false
  @State private var plan: MovePlan?
  @State private var manual = [String]()
  @State private var previews: [String: [String]] = [:]
  @State private var reviewing = false
  @Environment(\.dismiss) var dismiss
  var body: some View {
    NavigationStack {
      Form {
        switch action {
        case .report:
          Section {
            LabeledContent("Notes", value: "\(library.index.documents.count)")
            LabeledContent("Folders", value: "\(library.index.folders.count)")
            LabeledContent("Other files", value: "\(library.index.assets.count)")
          } footer: {
            Text(
              "Cairn supports Markdown, handwritten notes and Canvas documents. Hidden settings and plugin files stay untouched."
            )
          }
          MigrationSection(index: library.index).id(library.indexRevision)
          Section(library.index.warnings.isEmpty ? "No warnings" : "Warnings") {
            ForEach(library.index.warnings, id: \.self) { warning in
              Label(warning, systemImage: "exclamationmark.triangle")
                .symbolRenderingMode(.multicolor)
            }
          }
          if !library.index.sharedNoteNames.isEmpty {
            Section {
              DisclosureGroup("Shared note names (\(library.index.sharedNoteNames.count))") {
                ForEach(library.index.sharedNoteNames, id: \.self) { paths in
                  VStack(alignment: .leading, spacing: 4) {
                    Text((paths[0] as NSString).lastPathComponent).font(.headline)
                    ForEach(paths, id: \.self) { path in
                      Text(path).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                  }
                }
              }
            } footer: {
              Text(
                "Notes in different folders can share a name. Include the folder path in links to specify which note to open."
              )
            }
          }
        case .trash:
          if library.index.trash.isEmpty {
            Label("Trash is empty", systemImage: "trash").foregroundStyle(.secondary)
          }
          ForEach(library.index.trash) { entry in
            HStack {
              Label {
                VStack(alignment: .leading) {
                  Text((entry.path as NSString).lastPathComponent)
                  let parent = (entry.path as NSString).deletingLastPathComponent
                  if !parent.isEmpty { Text(parent).font(.caption).foregroundStyle(.secondary) }
                  if let removed = entry.removed {
                    Text(removed.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                      .foregroundStyle(.secondary)
                  }
                }
              } icon: {
                Image(systemName: VaultIndex.icon(entry.path))
              }
              Spacer()
              Button("Restore") {
                if VaultIndex.isInk(entry.path), let root = library.root {
                  do { try SavedPair.requireInkAccess(root, path: entry.path) } catch {
                    library.error = error.localizedDescription
                    return
                  }
                }
                library.perform { disk in
                  try disk.restore(entry)
                  return entry.path
                }
              }
            }
          }
        default:
          if action == .note {
            Picker("Note type", selection: $handwritten) {
              Text("Markdown").tag(false)
              Text("Handwritten").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: handwritten) { _, _ in library.error = nil }
          }
          TextField("Folder/Name", text: $name).onSubmit { submit() }
          Text("Use / for nested folders. Missing folders will be created.").foregroundStyle(
            .secondary)
          if action == .note {
            if handwritten {
              Picker("Canvas size", selection: $infiniteCanvas) {
                Text("Pages").tag(false)
                Text("Infinite canvas").tag(true)
              }.pickerStyle(.menu)
              Picker("Paper template", selection: $paper) {
                ForEach(InkDocument.Paper.allCases, id: \.self) { option in
                  Text(option.title).tag(option)
                }
              }
            } else {
              Picker("Template", selection: $template) {
                Text("Blank note").tag("")
                ForEach(library.templates, id: \.self) {
                  Text($0).tag($0)
                }
              }
            }
          }
          if reviewing { ProgressView("Checking links…") }
          if let plan {
            Section {
              if !plan.changes.isEmpty && plan.to.contains(where: { "%#[]|".contains($0) }) {
                Label(
                  "Obsidian may not follow rewritten wikilinks to this name. Review the files below or choose a name without %, #, brackets or pipes.",
                  systemImage: "exclamationmark.triangle"
                ).foregroundStyle(.orange)
              }
              if !manual.isEmpty {
                Label(
                  "Review manually · these references will not be updated",
                  systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.orange)
                ForEach(manual.indices, id: \.self) { i in
                  Text(verbatim: manual[i]).textSelection(.enabled)
                }
              }
              if plan.changes.isEmpty { Text("No automatic link updates.") }
              ForEach(plan.changes, id: \.path) { change in
                DisclosureGroup {
                  let preview = previews[change.path] ?? []
                  ForEach(preview.indices, id: \.self) { i in
                    Text(verbatim: preview[i]).font(.callout.monospaced()).textSelection(.enabled)
                  }
                } label: {
                  Label(change.path, systemImage: "link")
                }
              }
            } header: {
              Text("Move to \(plan.to) and update links in \(plan.changes.count) files")
            }
          }
        }
        if let error = library.error {
          Label(error, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
        }
      }
      .formStyle(.grouped)
      .navigationTitle(action.rawValue)
      .onChange(of: name) { _, _ in
        plan = nil
        previews = [:]
        library.error = nil
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(action == .report || action == .trash ? "Done" : "Cancel") {
            library.error = nil
            dismiss()
          }
        }
        if action != .report && action != .trash {
          ToolbarItem(placement: .confirmationAction) {
            Button(action == .move ? (plan == nil ? "Review" : "Move") : "Create") { submit() }
              .disabled(name.isEmpty)
          }
        }
      }
    }
    .frame(minWidth: 300, minHeight: 320)
    .disabled(library.busy || reviewing)
    .interactiveDismissDisabled(library.busy || reviewing)
  }
  func submit() {
    guard !reviewing else { return }
    if action == .move, plan == nil, let source = library.selection {
      do {
        let destination =
          try VaultIndex.isInk(source) ? VaultDisk.inkPath(name) : VaultDisk.notePath(name)
        reviewing = true
        Task { [index = library.index, revision = library.revision] in
          defer { reviewing = false }
          do {
            let reviewed = try await Task.detached(priority: .userInitiated) {
              let result = try index.plan(from: source, to: destination)
              return (
                result,
                Dictionary(uniqueKeysWithValues: result.changes.map { ($0.path, $0.linkPreview) }),
                index.manualReferences(from: source)
              )
            }.value
            guard revision == library.revision, library.selection == source else {
              throw NoteError.changed
            }
            manual = reviewed.2
            previews = reviewed.1
            plan = reviewed.0
          } catch { library.error = error.localizedDescription }
        }
      } catch {
        library.error = error.localizedDescription
      }
      return
    }
    if action == .note && handwritten {
      do {
        let path = try VaultDisk.inkPath(name)
        guard let root = library.root else { return }
        try SavedPair.requireInkAccess(root, path: path)
        library.perform(editNewDrawing: true) { [paper, infiniteCanvas] disk in
          try disk.createInk(path, paper: paper, infiniteCanvas: infiniteCanvas)
          return path
        }
      } catch { library.error = error.localizedDescription }
      return
    }
    let selected = library.selection
    if let plan, let root = library.root,
      VaultIndex.isInk(plan.from) || plan.changes.contains(where: { VaultIndex.isInk($0.path) })
    {
      do {
        try SavedPair.requireInkAccess(
          root, paths: [plan.from, plan.to] + plan.changes.map(\.path))
      } catch {
        library.error = error.localizedDescription
        return
      }
    }
    if let plan {
      let record = library.syncAction(from: plan.from, to: plan.to)
      library.perform(moving: plan) { disk in
        try disk.move(plan)
        record()
        return plan.to
      }
      return
    }
    library.create { [action, name, template] disk in
      if action == .folder {
        try disk.folder(name)
        return VaultIndex.storedExactly(name, root: disk.root) ? .folder(name) : .rescan(select: selected)
      }
      let path = try VaultDisk.notePath(name)
      try disk.createNote(path, template: template, stamp: NoteStamp())
      return try Library.createdNote(path, disk: disk)
    }
  }
}
