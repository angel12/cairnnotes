import SwiftUI

struct SavedLayout: Codable, Equatable {
  let name: String
  var tabs: [String]
  var selection: String?
  var reference: String?
  let query: String
  var history: NavigationTrail?

  func available(in paths: [String]) -> Self {
    let valid = Set(paths)
    var copy = self
    copy.history?.remap({ $0 }, valid: valid)
    copy.tabs = Array(tabs.filter(valid.contains).prefix(8))
    copy.selection = selection.flatMap { valid.contains($0) ? $0 : nil } ?? copy.tabs.first
    if var trail = copy.history, trail.current == nil, let fallback = copy.selection {
      trail.current =
        trail.back.last?.path == fallback ? trail.back.popLast() : Visit(path: fallback)
      copy.history = trail
    }
    copy.reference = reference.flatMap { valid.contains($0) ? $0 : nil }
    return copy
  }
}

struct WorkspaceSettings: Codable {
  var locations: [Visit]?
  var bookmarks = [String]()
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
    locations = locations?.map { Visit(path: moves[$0.path] ?? $0.path, fragment: $0.fragment) }
    if let notes = todos?.notes { todos?.notes = remap(notes) }
    for i in layouts.indices {
      layouts[i].history?.remap { moves[$0] ?? $0 }
      layouts[i].tabs = remap(layouts[i].tabs)
      layouts[i].selection = layouts[i].selection.map { moves[$0] ?? $0 }
      layouts[i].reference = layouts[i].reference.map { moves[$0] ?? $0 }
    }
  }
  static func decode(_ data: Data) -> Self {
    (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
  }
}

struct LayoutsView: View {
  @ObservedObject var library: Library
  @AppStorage private var data: Data
  @AppStorage("cairn.theme") private var theme = "System"
  @AppStorage("cairn.graphKey") private var graphKey = "g"
  @AppStorage("cairn.layoutKey") private var layoutKey = "l"
  @AppStorage("cairn.boardKey") private var boardKey = "b"
  @State private var name = ""
  init(library: Library, root: URL) {
    self.library = library
    _data = AppStorage(wrappedValue: Data(), WorkspaceSettings.key(root))
  }
  private var settings: WorkspaceSettings { WorkspaceSettings.decode(data) }
  private func update(_ edit: (inout WorkspaceSettings) -> Void) {
    var next = settings
    edit(&next)
    if let encoded = try? JSONEncoder().encode(next) { data = encoded }
  }
  private func shortcut(_ title: String, _ key: Binding<String>) -> some View {
    Picker(title, selection: key) {
      ForEach(["g", "l", "b", "k", "j", "u", "y", "e", "r", "m"], id: \.self) { k in
        if k == key.wrappedValue || ![graphKey, layoutKey, boardKey].contains(k) {
          Text("⌃⌘" + k.uppercased()).tag(k)
        }
      }
    }
  }
  var body: some View {
    NavigationStack {
      Form {
        Section("Bookmarks") {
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
        Section("Saved searches") {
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
          Text(
            "Try [region:west] (Lake OR Forest) -path:Archive. Search task-todo:pack or task-done:pack for checkbox text."
          ).font(.caption)
        }
        Section("Workspaces") {
          TextField("Workspace name", text: $name)
          Button("Save tabs, reference and search") {
            let layout = SavedLayout(
              name: name, tabs: library.tabs, selection: library.selection,
              reference: library.reference, query: library.search, history: library.trail)
            update { $0.layouts.append(layout) }
            name = ""
          }.disabled(
            name.trimmingCharacters(in: .whitespaces).isEmpty
              || settings.layouts.contains { $0.name == name })
          ForEach(settings.layouts, id: \.name) { layout in
            HStack {
              Button(layout.name) {
                guard !library.locked else { return }
                let next = layout.available(in: library.index.documents)
                let history = next.history
                guard library.select(next.selection, fragment: history?.current?.fragment) else {
                  return
                }
                if let history, history.current?.path == next.selection { library.trail = history }
                library.tabs = next.tabs
                library.reference = next.reference
                library.search = next.query
                library.action = nil
              }
              Spacer()
              remove { update { $0.layouts.removeAll { $0.name == layout.name } } }
            }
          }
        }
        Section("Appearance and keyboard") {
          Picker("Theme", selection: $theme) {
            ForEach(["System", "Light", "Dark"], id: \.self) { Text($0) }
          }
          shortcut("Graph", $graphKey)
          shortcut("Workspaces", $layoutKey)
          shortcut("Canvas and Bases", $boardKey)
        }
      }.formStyle(.grouped).buttonStyle(.borderless)
        .navigationTitle("Workspaces")
        .toolbar { Button("Done") { library.action = nil } }
    }.frame(minWidth: 315, idealWidth: 520, minHeight: 410, idealHeight: 600)
  }
  private func remove(_ action: @escaping () -> Void) -> some View {
    Button("Remove", systemImage: "trash", role: .destructive, action: action).labelStyle(.iconOnly)
  }
}
