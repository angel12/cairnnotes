import SwiftUI

struct SavedLayout: Codable, Equatable {
  let name: String
  var tabs: [String]
  var selection: String?
  var reference: String?
  let query: String

  func available(in paths: [String]) -> Self {
    let valid = Set(paths)
    var copy = self
    copy.tabs = Array(tabs.filter(valid.contains).prefix(8))
    copy.selection = selection.flatMap { valid.contains($0) ? $0 : nil } ?? copy.tabs.first
    copy.reference = reference.flatMap { valid.contains($0) ? $0 : nil }
    return copy
  }
}

struct WorkspaceSettings: Codable {
  var bookmarks = [String]()
  var layouts = [SavedLayout]()
  var searches = [String]()
  // Optional, so settings saved before to-dos existed still decode.
  var todos: TodoScope?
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
    func remap(_ paths: [String]) -> [String] {
      var seen = Set<String>()
      return paths.map { moves[$0] ?? $0 }.filter { seen.insert($0).inserted }
    }
    settings.bookmarks = remap(settings.bookmarks)
    if let notes = settings.todos?.notes { settings.todos?.notes = remap(notes) }
    for i in settings.layouts.indices {
      settings.layouts[i].tabs = remap(settings.layouts[i].tabs)
      settings.layouts[i].selection = settings.layouts[i].selection.map { moves[$0] ?? $0 }
      settings.layouts[i].reference = settings.layouts[i].reference.map { moves[$0] ?? $0 }
    }
    if let encoded = try? JSONEncoder().encode(settings) {
      UserDefaults.standard.set(encoded, forKey: storageKey)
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
            "Combine tag:, path:, task:, links:, linkedby: or is:orphan with OR. Prefix a term with a hyphen to exclude it."
          ).font(.caption)
        }
        Section("Workspaces") {
          TextField("Workspace name", text: $name)
          Button("Save tabs, reference and search") {
            let layout = SavedLayout(
              name: name, tabs: library.tabs, selection: library.selection,
              reference: library.reference, query: library.search)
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
                guard library.select(next.selection) else { return }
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
