import SwiftUI

/// The notes and folders a vault's to-do list reads.
struct TodoScope: Codable, Equatable, Sendable {
  var everything = true
  var folders: [String] = []
  var notes: [String] = []

  /// True when a selected folder already covers `path`.
  func inherits(_ path: String) -> Bool { folders.contains { path.hasPrefix($0 + "/") } }
  func includes(note path: String) -> Bool { notes.contains(path) || inherits(path) }

  mutating func toggle(_ path: String, folder: Bool) {
    let list = folder ? \TodoScope.folders : \TodoScope.notes
    if self[keyPath: list].contains(path) {
      self[keyPath: list].removeAll { $0 == path }
    } else {
      self[keyPath: list].append(path)
    }
  }
}

struct Todo: Identifiable, Equatable, Sendable {
  /// Checking an item keeps its offset, so the row keeps its identity.
  struct ID: Hashable, Sendable {
    let path: String
    let marker: UInt64
  }
  let path: String
  let task: NoteTask
  /// The note text the offset belongs to.
  let source: String
  var id: ID { ID(path: path, marker: task.marker) }
}

struct TodoGroup: Identifiable, Sendable {
  let path: String
  let source: String
  let items: [Todo]
  var id: String { path }
}

extension VaultIndex {
  func todos(note path: String) -> TodoGroup? {
    guard hasTasks(path), let body = text[path] else { return nil }
    let items = noteTasks(source: body).map { Todo(path: path, task: $0, source: body) }
    return items.isEmpty ? nil : TodoGroup(path: path, source: body, items: items)
  }

  /// Checkboxes in scope, grouped by note. `excluding` applies only to all notes.
  /// Notes unchanged since `previous` are not parsed again.
  func todos(
    in scope: TodoScope, excluding: Set<String> = [], previous: [TodoGroup] = []
  ) -> [TodoGroup] {
    let known = Dictionary(uniqueKeysWithValues: previous.map { ($0.path, $0) })
    return paths.compactMap { path in
      guard !Task.isCancelled,
        scope.everything ? !excluding.contains(path) : scope.includes(note: path)
      else { return nil }
      if let group = known[path], text[path]?.utf8.elementsEqual(group.source.utf8) == true {
        return group
      }
      return todos(note: path)
    }
  }
}

extension Library {
  /// Flip one checkbox in its note. Throws without writing if the item moved or changed.
  func toggle(_ todo: Todo) throws {
    guard installingRename != todo.path, incomingNote?.path != todo.path else {
      // The editor refreshes only once this sheet is closed.
      throw VaultIssue("Sync is updating “" + todo.path + "”. Close To-dos, then try again.")
    }
    guard let root, !locked, autosave() else {
      throw VaultIssue("Wait for the vault to finish its current work, then try again.")
    }
    let path = todo.path
    guard !index.drafts.contains(where: { $0.path == path }) else {
      throw VaultIssue("Save or discard the draft of “" + path + "” first.")
    }
    let disk = VaultDisk(root: root)
    guard !disk.hasDraft(path) else {
      throw VaultIssue("“" + path + "” has unsaved edits in another window or a kept draft.")
    }
    #if os(macOS)
      guard !Self.agentReviewBlocked(root, target: path) else {
        throw VaultIssue("Another window is still saving. Try again in a moment.")
      }
      guard !openElsewhere(path) else {
        throw VaultIssue("“" + path + "” is open in another window. Check the item there.")
      }
    #endif
    let stale = VaultIssue("“" + path + "” changed. Check the updated list and try again.")
    guard let body = index.text[path], body.utf8.elementsEqual(todo.source.utf8),
      let marker = Int(exactly: todo.task.marker)
    else { throw stale }
    let file = try disk.file(path)
    let data = try file.read()
    guard let current = String(data: data, encoding: .utf8) else { throw NoteError.invalidText }
    guard current.utf8.elementsEqual(body.utf8) else {
      if path == selection {
        // The editor still holds the older text, and may be waiting for a sync refresh.
        throw VaultIssue("“" + path + "” changed on disk. Close To-dos and refresh the vault.")
      }
      // Edited outside Cairn since the last refresh; list what is there now.
      index.saved(path: path, body: current)
      throw stale
    }
    let state = NSRange(location: marker + 1, length: 1)
    let updated = (body as NSString).replacingCharacters(in: state, with: todo.task.checked ? " " : "x")
    if path == selection, let composer {
      // Edit through the open editor to keep its undo history and live session.
      guard composer.liveText.utf8.elementsEqual(body.utf8) else { throw stale }
      let caret = composer.liveSelection
      composer.insert(todo.task.checked ? " " : "x", at: state)
      composer.liveSelection = caret
      guard autosave(), index.text[path]?.utf8.elementsEqual(updated.utf8) == true else {
        throw VaultIssue("Could not save “" + path + "”. Open the note to review it.")
      }
      return
    }
    // Decoding drops a byte-order mark; keep it in the file.
    let mark = data.prefix(max(0, data.count - body.utf8.count))
    try file.replace(mark + Data(updated.utf8), expecting: data)
    saved(path: path, body: updated)
  }
}

struct TodosView: View {
  enum Filter: String, CaseIterable { case open = "Open", done = "Completed", all = "All" }
  @ObservedObject var library: Library
  @AppStorage private var data: Data
  @State private var filter = Filter.open
  @State private var query = ""
  @State private var groups: [TodoGroup]?
  /// Items toggled here stay listed, so a mistaken tap can be undone in place.
  @State private var touched = Set<Todo.ID>()
  @State private var choosing = false
  @State private var error: String?

  init(library: Library, root: URL) {
    self.library = library
    _data = AppStorage(wrappedValue: Data(), WorkspaceSettings.key(root))
  }

  private var scope: TodoScope { WorkspaceSettings.decode(data).todos ?? TodoScope() }
  private func setScope(_ scope: TodoScope) {
    var settings = WorkspaceSettings.decode(data)
    settings.todos = scope
    if let encoded = try? JSONEncoder().encode(settings) { data = encoded }
  }

  private struct Request: Equatable {
    let revision: Int
    let scope: TodoScope
  }

  private func visible(_ groups: [TodoGroup]) -> [TodoGroup] {
    groups.compactMap { group in
      let items = group.items.filter { item in
        (filter == .all || item.task.checked == (filter == .done) || touched.contains(item.id))
          && (query.isEmpty || item.task.text.localizedCaseInsensitiveContains(query)
            || group.path.localizedCaseInsensitiveContains(query))
      }
      return items.isEmpty ? nil : TodoGroup(path: group.path, source: group.source, items: items)
    }
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        VStack(spacing: 10) {
          Picker("Show", selection: $filter) {
            ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
          }.pickerStyle(.segmented).labelsHidden()
          TextField("Filter by text or note", text: $query).textFieldStyle(.roundedBorder)
          HStack {
            Button(scopeLabel, systemImage: "folder") { choosing = true }
              .accessibilityHint("Choose notes and folders")
            Spacer()
            if let groups {
              Text("\(groups.reduce(0) { $0 + $1.items.count { !$0.task.checked } }) open")
                .foregroundStyle(.secondary).monospacedDigit()
            }
          }.font(.callout)
          if let error {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
              .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
          }
        }.padding()
        Divider()
        content.frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .navigationTitle("To-dos")
      .toolbar { Button("Done") { library.action = nil } }
      .navigationDestination(isPresented: $choosing) {
        TodoScopeView(index: library.index, scope: Binding(get: { scope }, set: setScope))
      }
      .onAppear { library.autosave() }
      .onChange(of: filter) { touched = [] }
      .task(id: Request(revision: library.indexRevision, scope: scope)) {
        let work = Task.detached(priority: .userInitiated) {
          [index = library.index, scope, templates = Set(library.templates), previous = groups ?? []]
          in
          index.todos(in: scope, excluding: templates, previous: previous)
        }
        let next = await withTaskCancellationHandler {
          await work.value
        } onCancel: {
          work.cancel()
        }
        if !Task.isCancelled { groups = next }
      }
    }.frame(minWidth: 320, idealWidth: 620, minHeight: 440, idealHeight: 640)
  }

  private var scopeLabel: String {
    if scope.everything { return "All notes" }
    let count = scope.folders.count + scope.notes.count
    return count == 0 ? "Choose notes…" : count == 1 ? "1 selected" : "\(count) selected"
  }

  @ViewBuilder private var content: some View {
    if let groups {
      let shown = visible(groups)
      if !shown.isEmpty {
        List {
          ForEach(shown) { group in
            Section {
              ForEach(group.items) { row($0) }
            } header: {
              header(group.path)
            }
          }
        }
      } else if !scope.everything && scope.folders.isEmpty && scope.notes.isEmpty {
        ContentUnavailableView {
          Label("No notes selected", systemImage: "folder")
        } actions: {
          Button("Choose notes…") { choosing = true }
        }
      } else if groups.isEmpty {
        ContentUnavailableView(
          "No to-dos", systemImage: "checklist",
          description: Text("Add a line such as “- [ ] Pack the tent” to a note."))
      } else if query.isEmpty {
        ContentUnavailableView(
          filter == .open ? "Everything is done" : "Nothing completed yet", systemImage: "checklist")
      } else {
        ContentUnavailableView.search(text: query)
      }
    } else {
      ProgressView()
    }
  }

  private func header(_ path: String) -> some View {
    let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    let folder = (path as NSString).deletingLastPathComponent
    return HStack(spacing: 6) {
      Text(name).fontWeight(.semibold)
      if !folder.isEmpty { Text(folder).foregroundStyle(.secondary) }
    }.lineLimit(1).textCase(nil).help(path)
  }

  private func row(_ todo: Todo) -> some View {
    let task = todo.task
    let title = task.text.isEmpty ? "Untitled" : task.text
    return HStack(alignment: .firstTextBaseline, spacing: 10) {
      Button {
        do {
          try library.toggle(todo)
          touched.insert(todo.id)
          error = nil
        } catch { self.error = error.localizedDescription }
        // Show the note as it is now, without waiting for the next scan.
        if let i = groups?.firstIndex(where: { $0.path == todo.path }) {
          if let group = library.index.todos(note: todo.path) {
            groups?[i] = group
          } else {
            groups?.remove(at: i)
          }
        }
      } label: {
        Image(systemName: task.checked ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(task.checked ? Color.green : Color.secondary).imageScale(.large)
          .padding(8).contentShape(Rectangle())
      }
      .padding(-8)
      .accessibilityLabel(title)
      .accessibilityValue(task.checked ? "Done" : "Open")
      .disabled(library.locked)
      Button {
        library.navigate(todo.path)
        guard library.selection == todo.path else { return }
        library.markerJump = todo
        library.action = nil
      } label: {
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: title).strikethrough(task.checked).lineLimit(4)
            .foregroundStyle(task.checked || task.text.isEmpty ? .secondary : .primary)
          if !task.heading.isEmpty {
            Text(verbatim: task.heading).font(.caption).foregroundStyle(.secondary).lineLimit(1)
          }
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
      }
      .accessibilityHint("Opens the note")
      .disabled(library.locked)
    }
    .buttonStyle(.plain)
    .padding(.leading, CGFloat(min(task.depth, 4)) * 20)
  }
}

struct TodoScopeView: View {
  let index: VaultIndex
  @Binding var scope: TodoScope

  private func markdown(_ nodes: [VaultNode]) -> [VaultNode] {
    nodes.compactMap { node in
      guard let children = node.children else { return VaultIndex.isInk(node.id) ? nil : node }
      return VaultNode(id: node.id, children: markdown(children))
    }
  }

  var body: some View {
    let folders = Set(index.folders)
    let notes = Set(index.paths)
    let missing =
      scope.folders.filter { !folders.contains($0) }.map { ($0, true) }
      + scope.notes.filter { !notes.contains($0) }.map { ($0, false) }
    List {
      Section {
        Toggle("All notes", isOn: $scope.everything)
      } footer: {
        Text(
          scope.everything
            ? "Notes in the templates folder are skipped."
            : "A folder includes its subfolders and any notes added later.")
      }
      if !scope.everything {
        if !missing.isEmpty {
          Section("Missing") {
            ForEach(missing, id: \.0) { path, folder in
              choice(path, label: path, folder: folder)
            }
          }
        }
        Section("Notes and folders") {
          OutlineGroup(markdown(index.tree), children: \.children) { node in
            choice(node.id, label: node.label, folder: node.children != nil)
          }
        }
      }
    }.navigationTitle("Choose notes")
  }

  private func choice(_ path: String, label: String, folder: Bool) -> some View {
    let inherited = scope.inherits(path)
    let selected = inherited || (folder ? scope.folders : scope.notes).contains(path)
    return Button {
      scope.toggle(path, folder: folder)
    } label: {
      HStack {
        Label(label, systemImage: folder ? "folder" : "doc.text")
        Spacer()
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
      }.contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(inherited)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}
