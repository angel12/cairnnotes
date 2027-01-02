import SwiftUI

/// Unsaved and syncing state for one note open in this window. Every pane's editor
/// has its own, so saving, merging or renaming one note cannot touch another.
@MainActor final class OpenNote {
  struct PendingEdit {
    let pipeline: DraftPipeline
    let disk: VaultDisk
    let path: String
    let original: Data
    let text: String
    let canRebase: () -> Bool
    let completion: (Data?, [NoteLink], String) -> Void
  }

  private let willChange: () -> Void
  init(willChange: @escaping () -> Void) { self.willChange = willChange }

  var dirty = false {
    // Publishing an unchanged value still re-renders every observer on each keystroke.
    willSet { if newValue != dirty { willChange() } }
    didSet { if !dirty { dropPending() } }
  }
  var pending: PendingEdit?
  // Only rebase an editor buffer across the exact replacement made by sync.
  var incoming: (path: String, before: Data, after: Data)?
  /// Sync is replacing or renaming the file. Edits are kept as a draft until it finishes.
  var installing = false
  /// Where sync moved the file before this editor followed it.
  var renamedTo: String?
  /// The note's editor, so leaving it commits an open input-method composition first.
  weak var composer: EditorSession?
  weak var liveSession: LiveSync?
  var rebaseRetry: Task<Void, Never>?

  func cancelRetry() {
    rebaseRetry?.cancel()
    rebaseRetry = nil
  }

  /// A pending edit refers back to the library and the editor, and would keep both alive.
  func dropPending() {
    pending = nil
    cancelRetry()
  }
}

/// One editor area with its own tabs, history and place in the note.
struct NotePane: Identifiable {
  let id: UUID
  var tabs: [String]
  private(set) var selection: String?
  var trail = NavigationTrail()
  var anchor: String?
  var inkJump: InkJump?
  /// A to-do whose marker the editor should reveal once.
  var markerJump: Todo?
  var newDrawing: String?
  var editorRevision = UUID()

  init(id: UUID = UUID(), tabs: [String] = []) {
    self.id = id
    self.tabs = tabs
  }

  mutating func show(_ path: String?, pins: Int) {
    if selection != path {
      newDrawing = nil
      inkJump = nil
      markerJump = nil
    }
    // Assigned even when equal: a Unicode-only rename changes the stored spelling.
    selection = path
    track(path, pins: pins)
  }

  mutating func track(_ path: String?, pins: Int) {
    guard let path, !tabs.contains(path) else { return }
    if tabs.count >= Library.tabLimit { tabs.remove(at: min(pins, tabs.count - 1)) }
    tabs.append(path)
  }

  mutating func open(_ path: String?, fragment: String? = nil, pins: Int) {
    let source = selection
    if source != path { show(path, pins: pins) }
    trail.visit(path.map { Visit(path: $0, fragment: fragment) })
    anchor = fragment
    if let path, VaultIndex.isInk(path) {
      anchor = nil
      inkJump = InkJump(fragment: fragment, source: source == path ? inkJump?.source : source)
    }
  }

  /// The closest other tab, preferring the one after `path`.
  func neighbor(of path: String, where usable: (String) -> Bool) -> String? {
    guard let i = tabs.firstIndex(of: path) else { return tabs.first(where: usable) }
    return (Array(tabs[(i + 1)...]) + tabs[..<i].reversed()).first(where: usable)
  }

  /// Put an ordinary tab before another one, or last. Pins keep the leading slots.
  mutating func place(_ path: String, before next: String?, pins: Int) {
    guard next != path, let i = tabs.firstIndex(of: path), i >= pins else { return }
    tabs.remove(at: i)
    let slot = next.flatMap { tabs.firstIndex(of: $0) } ?? tabs.count
    tabs.insert(path, at: max(slot, min(pins, tabs.count)))
  }
}

/// How the window arranges two panes. Hidden panes keep their editor and undo history.
enum PaneArrangement: Equatable {
  case single, columns, rows

  static func choose(width: CGFloat, compact: Bool, short: Bool, stacked: Bool) -> Self {
    if compact { return .single }
    if width >= 700, !stacked || short { return .columns }
    return short ? .single : .rows
  }
}

// The focused pane answers for the window: the sidebar, commands and sheets act on it.
extension Library {
  private var focusIndex: Int { panes.firstIndex { $0.id == focusedPane } ?? 0 }
  var focused: NotePane {
    get { panes[focusIndex] }
    set { panes[focusIndex] = newValue }
  }
  var selection: String? { focused.selection }
  var tabs: [String] {
    get { focused.tabs }
    set { focused.tabs = newValue }
  }
  var trail: NavigationTrail {
    get { focused.trail }
    set { focused.trail = newValue }
  }
  var anchor: String? {
    get { focused.anchor }
    set { focused.anchor = newValue }
  }
  var inkJump: InkJump? { focused.inkJump }
  var markerJump: Todo? {
    get { focused.markerJump }
    set { focused.markerJump = newValue }
  }
  var newDrawing: String? { focused.newDrawing }
  var editorRevision: UUID { focused.editorRevision }

  var isSplit: Bool { panes.count > 1 }
  /// Notes on screen or in a hidden pane, the focused one first.
  var openPaths: [String] {
    ([focused] + panes.filter { $0.id != focusedPane }).compactMap(\.selection)
  }
  /// A note is shown in at most one pane, which owns its editor.
  func pane(showing path: String) -> NotePane? { panes.first { $0.selection == path } }
  func isOpen(_ path: String) -> Bool { pane(showing: path) != nil }
  func isShownElsewhere(_ path: String, than id: NotePane.ID? = nil) -> Bool {
    panes.contains { $0.id != id ?? focusedPane && $0.selection == path }
  }
  func updatePane(showing path: String, _ edit: (inout NotePane) -> Void) {
    guard let i = panes.firstIndex(where: { $0.selection == path }) else { return }
    edit(&panes[i])
  }

  // MARK: Open notes

  func note(_ path: String) -> OpenNote {
    if let note = openNotes[path] { return note }
    let note = OpenNote { [weak self] in self?.objectWillChange.send() }
    openNotes[path] = note
    return note
  }

  func setDirty(_ dirty: Bool, for path: String) {
    if dirty { note(path).dirty = true } else { openNotes[path]?.dirty = false }
  }

  /// Any open note has edits that are not saved to its file.
  var dirty: Bool {
    get { openNotes.values.contains { $0.dirty } }
    set { setDirty(newValue, for: selection ?? "") }
  }
  var composer: EditorSession? {
    get { openNotes[selection ?? ""]?.composer }
    set { note(selection ?? "").composer = newValue }
  }
  var incomingNote: (path: String, before: Data, after: Data)? {
    get { openNotes[selection ?? ""]?.incoming }
    set {
      if let newValue {
        note(newValue.path).incoming = newValue
      } else {
        openNotes[selection ?? ""]?.incoming = nil
      }
    }
  }
  /// Sync has replaced, or is about to replace, this note's file under its editor.
  func isReceivingSync(_ path: String) -> Bool {
    openNotes[path].map { $0.installing || $0.incoming != nil } ?? false
  }

  /// Forget notes that no pane shows. Their edits were saved or kept as drafts first.
  func releaseNotes() {
    let shown = Set(panes.map { $0.selection ?? "" })
    for (path, note) in openNotes where !shown.contains(path) {
      note.dropPending()
      openNotes[path] = nil
    }
  }

  func showFocused(_ path: String?) {
    focused.show(path, pins: pinnedTabs.count)
    releaseNotes()
  }

  /// Save the edits a navigation in the focused pane would leave behind.
  func saveLeaving() -> Bool {
    var saved = true
    for (path, note) in openNotes where !isShownElsewhere(path) {
      if !autosave(note) { saved = false }
    }
    return saved
  }

  /// Finish these notes' edits before moving them. A draft kept after a conflict still
  /// belongs to its editor, so it stops the move.
  func settle(_ paths: [String?]) -> Bool {
    for path in paths.compactMap({ $0 }) {
      guard let note = openNotes[path] else { continue }
      guard autosave(note), !note.dirty else {
        if error == nil {
          error = "Save or discard the changes in “" + path + "” before moving it."
        }
        return false
      }
    }
    return true
  }

  func commit(_ next: [NotePane], focus: NotePane.ID) {
    let previous = composer
    panes = next
    focusedPane = focus
    if previous !== composer { transferKeyboard(from: previous, to: focus) }
    if isSplit { reference = nil }
    releaseNotes()
  }

  // MARK: Vault changes

  func resetPanes() {
    for note in openNotes.values { note.dropPending() }
    openNotes.removeAll()
    panes = [NotePane(id: focusedPane)]
    reference = nil
  }

  /// Carry the unfocused pane through an index change. A renamed note stays in its pane.
  /// A missing one gives way to another tab, and a pane with no tabs left closes.
  func updateOtherPanes(
    documents: Set<String>, follow: (String) -> String, keep: (String) -> Bool = { _ in true }
  ) {
    guard isSplit else { return }
    // Swift treats canonically equivalent names as equal. Adopt the stored spelling.
    func stored(_ path: String) -> String? {
      documents.firstIndex(of: follow(path)).map { documents[$0] }
    }
    let taken = selection.map(follow)
    panes = panes.compactMap { current in
      guard current.id != focusedPane else { return current }
      var pane = current
      var seen = Set<String>()
      pane.trail.remap({ stored($0) ?? follow($0) }, valid: documents)
      pane.tabs = pane.tabs.compactMap(stored).filter { seen.insert($0).inserted }
      guard let before = pane.selection else { return pane }
      let same = stored(before).flatMap { $0 == taken ? nil : $0 }
      guard let path = same ?? pane.tabs.first(where: { $0 != taken }) else { return nil }
      pane.show(path, pins: pinnedTabs.count)
      pane.trail.reconcile(path)
      if path != before { pane.anchor = pane.trail.current?.fragment }
      if !before.utf8.elementsEqual(path.utf8) || !keep(path) {
        pane.editorRevision = UUID()
        // The new editor loads from disk, so there is nothing left to save or rebase.
        openNotes[path]?.dirty = false
        openNotes[path]?.incoming = nil
      }
      return pane
    }
    releaseNotes()
  }

  /// The focused note is gone. In a split, prefer the pane's own tabs, then close it.
  func replaceMissingSelection(from documents: [String]) {
    guard isSplit else { return showFocused(documents.first) }
    if let next = tabs.first(where: { !isShownElsewhere($0) }) { return showFocused(next) }
    dropFocusedPane()
  }

  func dropFocusedPane() {
    guard let other = panes.first(where: { $0.id != focusedPane }) else { return }
    commit([other], focus: other.id)
  }
}
