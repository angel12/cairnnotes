import SwiftUI

struct SavedLayout: Codable, Equatable {
  let name: String
  var tabs: [String]
  var selection: String?
  var reference: String?
  let query: String
  var history: NavigationTrail?
  // Optional, so layouts saved before editable splits still decode. The fields above
  // describe the focused pane, which is all that an earlier version restores.
  var panes: [SavedPane]?
  var focused: Int?
  var stacked: Bool?
  var sidebar: Bool?

  func available(in paths: [String]) -> Self {
    let valid = Set(paths)
    var copy = self
    copy.history?.remap({ $0 }, valid: valid)
    copy.tabs = Array(tabs.filter(valid.contains).prefix(8))
    copy.selection = selection.flatMap { valid.contains($0) ? $0 : nil } ?? copy.tabs.first
    copy.history?.reconcile(copy.selection)
    copy.reference = reference.flatMap { valid.contains($0) ? $0 : nil }
    if let panes {
      // A note is edited in one pane only, and a pane without notes is dropped.
      let reserved = Set(panes.prefix(2).compactMap(\.selection))
      var shown = Set<String>()
      var kept: [(Int, SavedPane)] = []
      for (i, saved) in panes.prefix(2).enumerated() {
        var pane = saved
        pane.tabs = Array(saved.tabs.filter(valid.contains).prefix(8))
        let candidates = [saved.selection].compactMap { $0 } + pane.tabs.filter { !reserved.contains($0) }
        guard let free = candidates.first(where: { valid.contains($0) && !shown.contains($0) })
        else { continue }
        shown.insert(free)
        pane.selection = free
        pane.history?.remap({ $0 }, valid: valid)
        pane.history?.reconcile(free)
        kept.append((i, pane))
      }
      copy.panes = kept.count > 1 ? kept.map(\.1) : nil
      copy.focused = kept.firstIndex { $0.0 == focused } ?? 0
      if kept.count == 1 {
        copy.tabs = kept[0].1.tabs
        copy.selection = kept[0].1.selection
        copy.history = kept[0].1.history
      }
    }
    return copy
  }
}

struct SavedPane: Codable, Equatable {
  var tabs: [String]
  var selection: String?
  var history: NavigationTrail?
}

extension Library {
  func layout(named name: String) -> SavedLayout {
    var layout = SavedLayout(
      name: name, tabs: tabs, selection: selection, reference: reference, query: search,
      history: trail)
    if isSplit {
      layout.panes = panes.map {
        SavedPane(tabs: $0.tabs, selection: $0.selection, history: $0.trail)
      }
      layout.focused = panes.firstIndex { $0.id == focusedPane }
      layout.stacked = stacked
    }
    // On iOS .automatic can compare equal to .detailOnly. Save the effective visibility.
    layout.sidebar = columns != .detailOnly
    return layout
  }

  /// Replace the window's panes. Nothing changes unless every open edit is safe first.
  @discardableResult
  func restore(_ layout: SavedLayout, root: URL) -> Bool {
    guard !locked, autosave() else { return false }
    let next = layout.available(in: index.documents)
    let saved =
      next.panes ?? [SavedPane(tabs: next.tabs, selection: next.selection, history: next.history)]
    var restored: [NotePane] = []
    for (i, item) in saved.enumerated() {
      // Reusing a pane keeps the editor of a note that stays where it was.
      var pane = panes.indices.contains(i) ? panes[i] : NotePane()
      // Opening a drawing normally points Back at the previous selection.
      // Only the restored workspace can supply that context here.
      pane.show(nil, pins: 0)
      pane.trail = NavigationTrail()
      pane.tabs = item.tabs
      pane.open(item.selection, fragment: item.history?.current?.fragment, pins: pinnedTabs.count)
      if let history = item.history, history.current?.path == item.selection { pane.trail = history }
      restored.append(pane)
    }
    let focus = next.panes == nil ? 0 : next.focused ?? 0
    commit(restored, focus: restored[restored.indices.contains(focus) ? focus : 0].id)
    restoreTabs(tabs, root: root, documents: Set(index.documents), selected: selection)
    reference = isSplit ? nil : next.reference
    if let stacked = next.stacked { self.stacked = stacked }
    if let sidebar = next.sidebar { columns = sidebar ? .all : .detailOnly }
    search = next.query
    return true
  }
}

struct WorkspaceSettings: Codable {
  var locations: [Visit]?
  var bookmarks = [String]()
  var pinnedTabs: [String]?
  var layouts = [SavedLayout]()
  var searches = [String]()
  // Optional, so settings saved before to-dos existed still decode.
  var todos: TodoScope?
  // The last sync in each folder whose renames were applied to these paths.
  var renames: [String: UUID]?
  static func key(_ root: URL) -> String {
    "workspace."
      + ((try? SyncIdentity.account(root)) ?? VaultDisk(root: root).state.lastPathComponent)
  }
  static func moved(_ plan: MovePlan, root: URL) {
    CaptureSettings.moved([plan.from: plan.to], root: root)
    moved([plan.from: plan.to], root: root)
  }
  static func moved(_ moves: [String: String], root: URL) {
    let storageKey = key(root)
    guard let data = UserDefaults.standard.data(forKey: storageKey),
      var settings = try? JSONDecoder().decode(Self.self, from: data)
    else { return }
    settings.move(moves)
    if let encoded = try? JSONEncoder().encode(settings) {
      UserDefaults.standard.set(encoded, forKey: storageKey)
    }
  }
  /// Apply a sync's renames once. Recovery can report the same sync again, and
  /// repeating a swap or chain of renames would point paths at the wrong notes.
  static func synced(
    _ moves: [String: String], template: [String: String], install: UUID, folder: String, root: URL
  ) {
    guard !moves.isEmpty || !template.isEmpty else { return }
    let storageKey = key(root)
    var settings = Self()
    if let data = UserDefaults.standard.data(forKey: storageKey) {
      guard let saved = try? JSONDecoder().decode(Self.self, from: data) else {
        CaptureSettings.moved(template, root: root)
        return
      }
      settings = saved
    }
    guard settings.renames?[folder] != install else { return }
    CaptureSettings.moved(template, root: root)
    settings.move(moves)
    settings.renames = (settings.renames ?? [:]).merging([folder: install]) { $1 }
    if let encoded = try? JSONEncoder().encode(settings) {
      UserDefaults.standard.set(encoded, forKey: storageKey)
    }
  }
  private mutating func move(_ moves: [String: String]) {
    func remap(_ paths: [String]) -> [String] {
      var seen = Set<String>()
      return paths.map { moves[$0] ?? $0 }.filter { seen.insert($0).inserted }
    }
    bookmarks = remap(bookmarks)
    pinnedTabs = pinnedTabs.map(remap)
    locations = locations?.map { Visit(path: moves[$0.path] ?? $0.path, fragment: $0.fragment) }
    if let notes = todos?.notes { todos?.notes = remap(notes) }
    for i in layouts.indices {
      layouts[i].history?.remap { moves[$0] ?? $0 }
      layouts[i].tabs = remap(layouts[i].tabs)
      layouts[i].selection = layouts[i].selection.map { moves[$0] ?? $0 }
      layouts[i].reference = layouts[i].reference.map { moves[$0] ?? $0 }
      layouts[i].panes = layouts[i].panes?.map { pane in
        var pane = pane
        pane.tabs = remap(pane.tabs)
        pane.selection = pane.selection.map { moves[$0] ?? $0 }
        pane.history?.remap { moves[$0] ?? $0 }
        return pane
      }
    }
  }
  static func decode(_ data: Data) -> Self {
    (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
  }
}

struct LayoutsView: View {
  @ObservedObject var library: Library
  @AppStorage private var data: Data
  let root: URL
  @State private var name = ""
  init(library: Library, root: URL) {
    self.library = library
    self.root = root
    _data = AppStorage(wrappedValue: Data(), WorkspaceSettings.key(root))
  }
  private var settings: WorkspaceSettings { WorkspaceSettings.decode(data) }
  private func update(_ edit: (inout WorkspaceSettings) -> Void) {
    var next = settings
    edit(&next)
    if let encoded = try? JSONEncoder().encode(next) { data = encoded }
  }
  var body: some View {
    NavigationStack {
      Form {
        Section("Bookmarks") {
          if library.selection == nil, settings.bookmarks.isEmpty,
            (settings.locations ?? []).isEmpty
          {
            Text("Open a note to bookmark it.").foregroundStyle(.secondary)
          }
          if let path = library.selection, !settings.bookmarks.contains(path) {
            Button("Bookmark " + path, systemImage: "bookmark") {
              update { $0.bookmarks.append(path) }
            }
          }
          if let visit = library.trail.current, visit.fragment != nil,
            !(settings.locations ?? []).contains(visit)
          {
            Button("Bookmark " + visit.title) {
              update { $0.locations = ($0.locations ?? []) + [visit] }
            }
          }
          ForEach(settings.locations ?? [], id: \.self) { visit in
            HStack {
              Button(visit.title) {
                library.action = nil
                library.navigate(visit.path, fragment: visit.fragment)
              }.disabled(!library.index.documents.contains(visit.path))
              Spacer()
              remove { update { $0.locations?.removeAll { $0 == visit } } }
            }
          }
          ForEach(settings.bookmarks, id: \.self) { path in
            HStack {
              Button(path) {
                library.action = nil
                library.navigate(path)
              }.disabled(!library.index.documents.contains(path))
              Spacer()
              remove { update { $0.bookmarks.removeAll { $0 == path } } }
            }
          }
        }
        Section {
          if !library.search.isEmpty, !settings.searches.contains(library.search) {
            Button("Save “" + library.search + "”") {
              update { $0.searches.append(library.search) }
            }
          }
          ForEach(settings.searches, id: \.self) { query in
            HStack {
              Button(query) {
                library.search = query
                library.action = nil
              }
              Spacer()
              remove { update { $0.searches.removeAll { $0 == query } } }
            }
          }
        } header: {
          Text("Saved searches")
        } footer: {
          Text(
            "Search in the sidebar, then return here to save it. Try [region:west] (Lake OR Forest) -path:Archive. Search task-todo:pack or task-done:pack for checkbox text."
          )
        }
        Section("Workspaces") {
          if let path = library.selection {
            PinTabButton(library: library, path: path)
          }
          TextField("Workspace name", text: $name)
          Button("Save panes, tabs and search") {
            let layout = library.layout(named: name)
            update { $0.layouts.append(layout) }
            name = ""
          }.disabled(
            name.trimmingCharacters(in: .whitespaces).isEmpty
              || settings.layouts.contains { $0.name == name })
          ForEach(settings.layouts, id: \.name) { layout in
            HStack {
              Button(layout.name) {
                if library.restore(layout, root: root) { library.action = nil }
              }
              Spacer()
              remove { update { $0.layouts.removeAll { $0.name == layout.name } } }
            }
          }
        }
      }.formStyle(.grouped).buttonStyle(.borderless)
        .navigationTitle("Bookmarks and workspaces")
        .inlineTitleOnMobile()
        .toolbar { Button("Done") { library.action = nil } }
    }.frame(minWidth: 315, idealWidth: 520, minHeight: 410, idealHeight: 600)
  }
  private func remove(_ action: @escaping () -> Void) -> some View {
    Button("Remove", systemImage: "trash", role: .destructive, action: action).labelStyle(.iconOnly)
  }
}
