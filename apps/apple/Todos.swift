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

  /// Neighbouring items under one heading of the note. The title is empty above the first.
  struct Heading: Identifiable {
    let title: String
    var items: [Todo]
    var id: Todo.ID? { items.first?.id }
  }

  var headings: [Heading] {
    items.reduce(into: []) { parts, item in
      if parts.last?.title == item.task.heading {
        parts[parts.count - 1].items.append(item)
      } else {
        parts.append(Heading(title: item.task.heading, items: [item]))
      }
    }
  }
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
  func toggle(_ todo: Todo) throws {
    try change(
      todo, TaskEdit(start: todo.task.marker + 1, length: 1, text: todo.task.checked ? " " : "x"))
  }

  func setDue(_ todo: Todo, to due: String?) throws { try change(todo, todo.dueEdit(due)) }

  /// Apply one edit planned from the item's source. Throws without writing if the note changed.
  private func change(_ todo: Todo, _ edit: TaskEdit) throws {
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
    // One vault can sit inside another, each with its own drafts, moves and syncs.
    for folder in VaultDisk.containing(path, in: root) {
      let name = folder.root.lastPathComponent
      if let account = try? SyncIdentity.account(folder.root), VaultReservation.isHeld(account) {
        throw VaultIssue("“" + name + "” is updating. Try again in a moment.")
      }
      guard !VaultDisk(root: folder.root).awaitsRecovery(folder.path) else {
        throw VaultIssue(
          "“" + name + "” has a draft or an interrupted move. Open that vault to finish it first.")
      }
    }
    #if os(macOS)
      guard !Self.agentReviewBlocked(root, target: path) else {
        throw VaultIssue("Another window is still saving. Try again in a moment.")
      }
    #endif
    guard !openElsewhere(path) else {
      throw VaultIssue("“" + path + "” is open in another window. Check the item there.")
    }
    let stale = VaultIssue("“" + path + "” changed. Check the updated list and try again.")
    guard let body = index.text[path], body.utf8.elementsEqual(todo.source.utf8) else { throw stale }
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
    let updated = (body as NSString).replacingCharacters(in: edit.range, with: edit.text)
    if path == selection, let composer {
      // Edit through the open editor to keep its undo history and live session.
      guard composer.liveText.utf8.elementsEqual(body.utf8) else { throw stale }
      composer.apply(edit)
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

extension [TodoGroup] {
  mutating func relist(_ path: String, from index: VaultIndex) {
    guard let i = firstIndex(where: { $0.path == path }) else { return }
    if let group = index.todos(note: path) { self[i] = group } else { remove(at: i) }
  }
}

/// A remembered vault read for its to-dos without opening it in a window.
@MainActor @Observable final class TodoVault: Identifiable {
  /// Folder access lasts as long as the list needs it.
  private final class Access: Sendable {
    let url: URL
    private let scoped: Bool
    init(_ url: URL) {
      self.url = url
      scoped = url.startAccessingSecurityScopedResource()
    }
    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
  }

  private struct Contents: Sendable {
    let access: Access
    let index: VaultIndex
    let templates: Set<String>
    let settings: String
  }

  let entry: RecentVault
  nonisolated var id: String { entry.id }
  /// Never shown in a window. It lends the vault the same checks and writes as an open one.
  private(set) var library: Library?
  private(set) var groups: [TodoGroup]?
  private(set) var failed = false
  private(set) var scope = TodoScope()
  private var unreadable = 0
  @ObservationIgnored private var access: Access?
  @ObservationIgnored private var templates = Set<String>()
  @ObservationIgnored private var settings = ""
  @ObservationIgnored private var loading: Task<Void, Never>?
  @ObservationIgnored private var listing: Task<Void, Never>?

  init(_ entry: RecentVault) {
    self.entry = entry
    // Slow or missing volumes must not hold up the other vaults.
    let work = Task.detached(priority: .userInitiated) {
      let access = Access(try entry.resolve())
      // Leave drafts and unfinished moves to the window that opens this vault.
      let index = try VaultIndex(VaultDisk(root: access.url), recoverDrafts: false)
      return Contents(
        access: access, index: index,
        templates: Set(CaptureSettings.load(access.url).templates(in: index.paths)),
        settings: WorkspaceSettings.key(access.url))
    }
    loading = Task { [weak self] in
      let result = await withTaskCancellationHandler {
        await work.result
      } onCancel: {
        work.cancel()
      }
      guard !Task.isCancelled else { return }
      self?.loaded(result)
    }
  }

  deinit {
    loading?.cancel()
    listing?.cancel()
  }

  private func loaded(_ result: Result<Contents, Error>) {
    guard case .success(let contents) = result else {
      failed = true
      return
    }
    let library = Library()
    // Not a window, so window-wide saves and reloads leave it alone.
    library.windowClosed()
    library.root = contents.access.url
    library.index = contents.index
    self.library = library
    access = contents.access
    templates = contents.templates
    settings = contents.settings
    scope = saved.todos ?? TodoScope()
    unreadable = contents.index.paths.count { contents.index.text[$0] == nil }
    list()
  }

  private var saved: WorkspaceSettings {
    WorkspaceSettings.decode(UserDefaults.standard.data(forKey: settings) ?? Data())
  }

  /// Saved with the vault, so its own list shows the same notes.
  func setScope(_ scope: TodoScope) {
    guard library != nil else { return }
    var next = saved
    if let latest = next.todos, latest != self.scope {
      // A rename or another window changed the choice. Show it instead of undoing it.
      self.scope = latest
      list()
      return
    }
    self.scope = scope
    next.todos = scope
    if let encoded = try? JSONEncoder().encode(next) {
      UserDefaults.standard.set(encoded, forKey: settings)
    }
    list()
  }

  private func list() {
    guard let library else { return }
    listing?.cancel()
    let work = Task.detached(priority: .userInitiated) {
      [index = library.index, scope, templates, previous = groups ?? []] in
      index.todos(in: scope, excluding: templates, previous: previous)
    }
    listing = Task { [weak self] in
      let next = await withTaskCancellationHandler {
        await work.value
      } onCancel: {
        work.cancel()
      }
      guard !Task.isCancelled else { return }
      self?.groups = next
      self?.listing = nil
    }
  }

  /// What the list should say about this vault besides its items.
  var notice: String? {
    if failed { return "Unavailable. Reconnect its drive, or use Open vault… to locate it." }
    if groups == nil { return "Reading notes…" }
    if unreadable > 0 {
      return unreadable == 1 ? "1 note could not be read." : "\(unreadable) notes could not be read."
    }
    if library?.index.completeNoteNames == false { return "Some folders could not be read." }
    return nil
  }

  func toggle(_ todo: Todo, from window: Library) throws {
    try change(todo, from: window) { try $0.toggle(todo) }
  }

  func setDue(_ todo: Todo, to due: String?, from window: Library) throws {
    try change(todo, from: window) { try $0.setDue(todo, to: due) }
  }

  private func change(
    _ todo: Todo, from window: Library, _ edit: (Library) throws -> Void
  ) throws {
    guard let library, let root = library.root else { throw NoteError.unavailable }
    // Vaults can overlap, and the editor would keep the older text.
    guard !window.shows(root.appending(path: todo.path)) else {
      throw VaultIssue("“" + todo.path + "” is open. Check the item there.")
    }
    // The settings key identifies the folder itself, not its path.
    guard WorkspaceSettings.key(root) == settings else {
      throw VaultIssue("“" + root.lastPathComponent + "” was replaced. Reopen To-dos to list it again.")
    }
    // A draft seen while listing may have been resolved since.
    if !VaultDisk(root: root).hasDraft(todo.path) {
      library.index.drafts.removeAll { $0.path == todo.path }
    }
    defer {
      groups?.relist(todo.path, from: library.index)
      // A listing already under way read the older text.
      if listing != nil { list() }
    }
    try edit(library)
  }
}

struct TodosView: View {
  enum Filter: String, CaseIterable { case open = "Open", done = "Completed", all = "All" }
  @ObservedObject var library: Library
  @ObservedObject private var history: RecentVaults
  @AppStorage private var data: Data
  @AppStorage("cairn.todoAllVaults") private var allVaults = false
  /// Paths of the vaults left out of All vaults.
  @AppStorage("cairn.todoHiddenVaults") private var hiddenData = Data()
  @State private var others: [TodoVault] = []
  @State private var filter = Filter.open
  @State private var due = DueFilter.any
  @State private var query = ""
  @State private var groups: [TodoGroup]?
  /// Items toggled here stay listed, so a mistaken tap can be undone in place.
  @State private var touched: [String: Set<Todo.ID>] = [:]
  @State private var choosing = false
  @State private var dating: Dating?
  @State private var error: String?

  init(library: Library, root: URL, history: RecentVaults = .shared) {
    self.library = library
    self.history = history
    _data = AppStorage(wrappedValue: Data(), WorkspaceSettings.key(root))
  }

  private var current: String { library.currentPath ?? "" }
  private var hidden: Set<String> {
    (try? JSONDecoder().decode(Set<String>.self, from: hiddenData)) ?? []
  }
  private func setHidden(_ hidden: Set<String>) {
    if let encoded = try? JSONEncoder().encode(hidden) { hiddenData = encoded }
  }
  private var otherEntries: [RecentVault] { history.entries.filter { $0.id != current } }
  private var spansVaults: Bool { allVaults && !otherEntries.isEmpty }
  private var wanted: [RecentVault] {
    spansVaults ? otherEntries.filter { !hidden.contains($0.id) } : []
  }
  private func title(_ id: String) -> String {
    history.entries.first { $0.id == id }.map(history.title) ?? (id as NSString).lastPathComponent
  }

  private struct Dating: Identifiable {
    let listing: Listing
    let todo: Todo
    var id: String { listing.id + "/" + todo.path + "/\(todo.task.marker)" }
  }

  /// One vault's part of the list. `vault` is nil for the open vault.
  private struct Listing: Identifiable {
    let id: String
    let vault: TodoVault?
    var groups: [TodoGroup]
  }

  private var listings: [Listing] {
    var result: [Listing] = []
    if !spansVaults || !hidden.contains(current) {
      result.append(Listing(id: current, vault: nil, groups: groups ?? []))
    }
    guard spansVaults else { return result }
    result += others.map { Listing(id: $0.id, vault: $0, groups: $0.groups ?? []) }
    // A vault inside another one lists the same files. Show each file once.
    var seen = Set<String>()
    for i in result.indices {
      let root = result[i].vault?.library?.currentPath ?? result[i].id
      result[i].groups.removeAll { !seen.insert(root + "/" + $0.path).inserted }
    }
    return result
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

  private func visible(_ listing: Listing) -> [TodoGroup] {
    let touched = touched[listing.id] ?? []
    return listing.groups.compactMap { group in
      let items = group.items.filter { item in
        ((filter == .all || item.task.checked == (filter == .done)) && due.includes(item.task.due)
          || touched.contains(item.id))
          && (query.isEmpty || item.task.text.localizedCaseInsensitiveContains(query)
            || group.path.localizedCaseInsensitiveContains(query))
      }
      return items.isEmpty ? nil : TodoGroup(path: group.path, source: group.source, items: items)
    }
  }

  var body: some View {
    let listings = listings
    NavigationStack {
      VStack(spacing: 0) {
        VStack(spacing: 10) {
          Picker("Show", selection: $filter) {
            ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
          }.pickerStyle(.segmented).labelsHidden()
          HStack {
            TextField("Filter by text or note", text: $query).textFieldStyle(.roundedBorder)
            Picker("Due", selection: $due) {
              ForEach(DueFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.menu).labelsHidden().fixedSize()
          }
          HStack {
            Button(scopeLabel, systemImage: "folder") { choosing = true }
              .accessibilityHint("Choose notes and folders")
            Spacer()
            if groups != nil {
              let items = listings.flatMap(\.groups).flatMap(\.items)
              Text("\(items.count { !$0.task.checked }) open")
                .foregroundStyle(.secondary).monospacedDigit()
            }
            if !otherEntries.isEmpty {
              Picker("Vaults", selection: $allVaults) {
                Text("This vault").tag(false)
                Text("All vaults").tag(true)
              }.pickerStyle(.menu).labelsHidden().fixedSize()
            }
          }.font(.callout)
          if let error {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
              .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
          }
        }.padding()
        Divider()
        content(listings).frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .navigationTitle("To-dos")
      .toolbar { Button("Done") { library.action = nil } }
      .navigationDestination(isPresented: $choosing) {
        let own = Binding(get: { scope }, set: setScope)
        if spansVaults {
          TodoVaultsView(
            current: current, index: library.index, scope: own, others: others,
            entries: otherEntries, title: title,
            hidden: Binding(get: { hidden }, set: setHidden))
        } else {
          TodoScopeView(index: library.index, scope: own)
        }
      }
      .onAppear { library.autosave() }
      .onChange(of: filter) { touched = [:] }
      .onChange(of: due) { touched = [:] }
      .sheet(item: $dating) { target in
        DuePicker(todo: target.todo) { setDue(target.todo, to: $0, in: target.listing) }
      }
      .onChange(of: wanted, initial: true) { _, wanted in
        others = wanted.map { entry in
          others.first { $0.entry == entry } ?? TodoVault(entry)
        }
      }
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
    if spansVaults {
      let count = wanted.count + (hidden.contains(current) ? 0 : 1)
      return count == 1 ? "1 vault" : "\(count) vaults"
    }
    if scope.everything { return "All notes" }
    let count = scope.folders.count + scope.notes.count
    return count == 0 ? "Choose notes…" : count == 1 ? "1 selected" : "\(count) selected"
  }

  @ViewBuilder private func content(_ listings: [Listing]) -> some View {
    if groups != nil {
      let shown = listings.map { Listing(id: $0.id, vault: $0.vault, groups: visible($0)) }
      let notices = others.filter { $0.notice != nil }
      if !notices.isEmpty || shown.contains(where: { !$0.groups.isEmpty }) {
        List {
          ForEach(shown) { listing in
            ForEach(listing.groups) { group in
              Section {
                ForEach(group.headings) { part in
                  if !part.title.isEmpty {
                    Text(verbatim: part.title).font(.subheadline.weight(.semibold))
                      .foregroundStyle(.secondary).lineLimit(2).accessibilityAddTraits(.isHeader)
                  }
                  ForEach(part.items) { row($0, in: listing) }
                }
              } header: {
                // The vault's name sits above its first note.
                let first = spansVaults && group.id == listing.groups.first?.id
                header(group.path, vault: first ? title(listing.id) : nil)
              }
            }
          }
          if !notices.isEmpty {
            Section {
              ForEach(notices) { vault in
                Label {
                  Text("\(title(vault.id)): \(vault.notice ?? "")")
                } icon: {
                  if vault.groups == nil && !vault.failed {
                    ProgressView().controlSize(.small)
                  } else {
                    Image(systemName: "exclamationmark.triangle")
                  }
                }.font(.callout).foregroundStyle(.secondary)
              }
            }
          }
        }
      } else if spansVaults && listings.isEmpty {
        ContentUnavailableView {
          Label("No vaults selected", systemImage: "folder")
        } actions: {
          Button("Choose vaults…") { choosing = true }
        }
      } else if !spansVaults && !scope.everything && scope.folders.isEmpty && scope.notes.isEmpty {
        ContentUnavailableView {
          Label("No notes selected", systemImage: "folder")
        } actions: {
          Button("Choose notes…") { choosing = true }
        }
      } else if listings.allSatisfy(\.groups.isEmpty) {
        ContentUnavailableView(
          "No to-dos", systemImage: "checklist",
          description: Text("Add a line such as “- [ ] Pack the tent” to a note."))
      } else if query.isEmpty && due != .any {
        ContentUnavailableView("No matching to-dos", systemImage: "calendar")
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

  private func header(_ path: String, vault: String?) -> some View {
    let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    let folder = (path as NSString).deletingLastPathComponent
    return VStack(alignment: .leading, spacing: 8) {
      if let vault {
        Text(vault).font(.title3.bold()).foregroundStyle(Color.primary).truncationMode(.head)
          .accessibilityAddTraits(.isHeader)
      }
      HStack(spacing: 6) {
        Text(name).fontWeight(.semibold)
        if !folder.isEmpty { Text(folder).foregroundStyle(.secondary) }
      }.help(path)
    }.lineLimit(1).textCase(nil)
  }

  private func toggle(_ todo: Todo, in listing: Listing) {
    change(todo, in: listing) {
      if let vault = listing.vault {
        try vault.toggle(todo, from: library)
      } else {
        try library.toggle(todo)
      }
    }
  }

  private func setDue(_ todo: Todo, to due: String?, in listing: Listing) {
    change(todo, in: listing) {
      let edit = try todo.dueEdit(due)
      if let vault = listing.vault {
        try vault.setDue(todo, to: due, from: library)
      } else {
        try library.setDue(todo, to: due)
      }
      // Later items in the note moved along with the text.
      touched[listing.id] = touched[listing.id].map { ids in
        Set(
          ids.map { id in
            id.path == todo.path
              ? Todo.ID(path: id.path, marker: UInt64(edit.moved(Int(id.marker)))) : id
          })
      }
    }
  }

  private func change(_ todo: Todo, in listing: Listing, _ edit: () throws -> Void) {
    do {
      try edit()
      touched[listing.id, default: []].insert(todo.id)
      error = nil
    } catch { self.error = error.localizedDescription }
    // Show the note as it is now, without waiting for the next scan.
    if listing.vault == nil { groups?.relist(todo.path, from: library.index) }
  }

  private func open(_ todo: Todo, in listing: Listing) {
    if let vault = listing.vault {
      guard let root = vault.library?.root else { return }
      library.openFolder(root, history: history, replacing: vault.entry, showing: todo)
    } else {
      library.navigate(todo.path)
      guard library.selection == todo.path else { return }
      library.markerJump = todo
    }
    library.action = nil
  }

  private func row(_ todo: Todo, in listing: Listing) -> some View {
    let task = todo.task
    let title = task.text.isEmpty ? "Untitled" : task.text
    return HStack(alignment: .firstTextBaseline, spacing: 10) {
      Button {
        toggle(todo, in: listing)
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
        open(todo, in: listing)
      } label: {
        Text(verbatim: title).strikethrough(task.checked).lineLimit(4)
          .foregroundStyle(task.checked || task.text.isEmpty ? .secondary : .primary)
          .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
      }
      .accessibilityHint(listing.vault == nil ? "Opens the note" : "Opens the note in its vault")
      .disabled(library.locked)
      Button {
        dating = Dating(listing: listing, todo: todo)
      } label: {
        Group {
          if let due = task.due {
            Text(DueDate.label(due)).font(.callout)
              .foregroundStyle(
                !task.checked && DueFilter.overdue.includes(due) ? Color.red : Color.secondary)
          } else {
            Image(systemName: "calendar.badge.plus").foregroundStyle(.tertiary)
          }
        }.padding(8).contentShape(Rectangle())
      }
      .padding(-8)
      .accessibilityLabel(
        task.due.map {
          (!task.checked && DueFilter.overdue.includes($0) ? "Overdue, " : "Due ")
            + DueDate.label($0)
        } ?? "Add due date")
      .accessibilityHint("Changes the due date of \(title)")
      .disabled(library.locked)
    }
    .buttonStyle(.plain)
    .padding(.leading, CGFloat(min(task.depth, 4)) * 20)
  }
}

/// Which vaults All vaults reads, and the notes chosen in each.
private struct TodoVaultsView: View {
  let current: String
  let index: VaultIndex
  @Binding var scope: TodoScope
  let others: [TodoVault]
  let entries: [RecentVault]
  let title: (String) -> String
  @Binding var hidden: Set<String>

  var body: some View {
    List {
      Section {
        toggle(current)
        ForEach(entries) { toggle($0.id) }
      } header: {
        Text("Vaults")
      } footer: {
        Text("Vaults you have opened on this device appear here.")
      }
      Section("Notes and folders") {
        if !hidden.contains(current) {
          NavigationLink(title(current)) { TodoScopeView(index: index, scope: $scope) }
        }
        ForEach(others) { vault in
          if let library = vault.library {
            NavigationLink(title(vault.id)) {
              TodoScopeView(
                index: library.index,
                scope: Binding(get: { vault.scope }, set: { vault.setScope($0) }))
            }
          }
        }
      }
    }.navigationTitle("Choose vaults")
  }

  private func toggle(_ id: String) -> some View {
    Toggle(
      title(id),
      isOn: Binding(
        get: { !hidden.contains(id) },
        set: { if $0 { hidden.remove(id) } else { hidden.insert(id) } }))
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
