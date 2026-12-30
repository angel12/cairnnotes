import SwiftUI

extension VaultIndex {
  func baseInputs() -> [BaseInput] {
    paths.compactMap { path in
      guard let body = text[path] else { return nil }
      var header = ""
      if body.hasPrefix("---\n") || body.hasPrefix("---\r\n") {
        let front = body.prefix(65545).split(
          omittingEmptySubsequences: false, whereSeparator: \.isNewline
        ).dropFirst()
        if let end = front.firstIndex(of: "---") {
          header = front[..<end].joined(separator: "\n")
        } else {
          header = "["
        }
      }
      return BaseInput(path: path, header: header, tags: noteTags(path))
    }
  }
}

struct BasesView: View {
  @ObservedObject var library: Library
  let root: URL
  let path: String
  @State private var table: TableResult?
  @State private var choices = [BaseViewInfo]()
  @State private var snapshot: (source: String, inputs: [BaseInput])?
  @State private var selected = 0
  @State private var editable = [String]()
  @State private var pending: BaseCheckbox?
  @State private var indexedText = [String: String]()
  @State private var saving = false
  private func save(_ change: BaseCheckbox) {
    guard !saving else { return }
    saving = true
    Task {
      defer { saving = false }
      do {
        let account = try SyncIdentity.account(root)
        let reservation = VaultReservation(account)
        await reservation.acquire()
        defer { reservation.release() }
        guard library.root == root, !library.dirty, !library.locked,
          !library.needsSyncReload(account)
        else { throw NoteError.changed }
        #if os(macOS)
          guard !library.openElsewhere(change.path) else {
            throw VaultIssue("Close this note in the other window first.")
          }
        #endif
        try SavedPair.requireInkAccess(root, path: change.path)
        try change.save(in: VaultDisk(root: root), base: path)
        library.syncGeneration = UUID()
        library.action = nil
        library.open(root, select: library.selection)
      } catch { self.error = error.localizedDescription }
    }
  }
  @State private var error: String?
  @State private var search = ""
  @State private var sort: Int?
  @State private var ascending = true
  @State private var filterColumn: Int?
  private func rows(_ table: TableResult) -> [TableRow] {
    let matches = table.rows.filter { row in
      if search.isEmpty { return true }
      if let filterColumn, row.cells.indices.contains(filterColumn) {
        return row.cells[filterColumn].localizedCaseInsensitiveContains(search)
      }
      return row.cells.contains { $0.localizedCaseInsensitiveContains(search) }
    }
    guard let sort, table.columns.indices.contains(sort),
      matches.allSatisfy({ $0.cells.indices.contains(sort) })
    else { return matches }
    return matches.sorted { a, b in
      let order = a.cells[sort].localizedStandardCompare(b.cells[sort])
      return ascending ? order == .orderedAscending : order == .orderedDescending
    }
  }
  var body: some View {
    VStack(spacing: 10) {
      if choices.count > 1 {
        Picker("View", selection: $selected) {
          ForEach(choices.indices, id: \.self) { i in
            Text(choices[i].title + (choices[i].supported ? "" : " (unsupported)")).tag(i)
          }
        }
      }
      if let error {
        ContentUnavailableView(
          "Table unavailable", systemImage: "tablecells", description: Text(error))
      } else if let table {
        ForEach(table.notices.indices, id: \.self) { i in
          Label(table.notices[i], systemImage: "info.circle").font(.caption)
        }
        if !table.columns.isEmpty {
          grid(table)
        } else {
          ContentUnavailableView(
            "This view is unsupported", systemImage: "tablecells",
            description: Text("Cairn displays table views only."))
        }
      } else {
        ProgressView().frame(maxHeight: .infinity)
      }
    }.padding().navigationTitle((path as NSString).lastPathComponent)
      .toolbar {
        Button("Close and refresh vault", systemImage: "arrow.clockwise") {
          library.action = nil
          library.open(root, select: library.selection)
        }.help("Close and refresh vault")
      }
      .disabled(saving)
      .interactiveDismissDisabled(saving)
      .alert(item: $pending) { change in
        Alert(
          title: Text("Update " + change.key + "?"),
          message: Text(change.path + (change.checked ? " · true → false" : " · false → true")),
          primaryButton: .default(Text("Save and refresh")) { save(change) },
          secondaryButton: .cancel())
      }
      .task {
        do {
          let loaded = try await Task.detached(priority: .userInitiated) {
            [index = library.index, root, path] in
            let bytes = try VaultDisk(root: root).file(path).read()
            guard let source = String(data: bytes, encoding: .utf8) else {
              throw VaultIssue("Expected UTF-8 YAML.")
            }
            return (
              try baseViews(source: source), source, index.baseInputs(), index.text,
              editableBaseColumns(source: source)
            )
          }.value
          guard !Task.isCancelled else { return }
          snapshot = (loaded.1, loaded.2)
          indexedText = loaded.3
          editable = loaded.4
          selected = loaded.0.firstIndex(where: { $0.supported }) ?? 0
          choices = loaded.0
        } catch { if !Task.isCancelled { self.error = collectionError(error) } }
      }
      .task(id: choices.isEmpty ? -1 : selected) { [selected] in
        guard let snapshot else { return }
        table = nil
        sort = nil
        ascending = true
        search = ""
        filterColumn = nil
        error = nil
        do {
          let result = try await Task.detached(priority: .userInitiated) {
            try baseTable(
              source: snapshot.source, inputs: snapshot.inputs, selected: UInt32(selected))
          }.value
          guard !Task.isCancelled, self.selected == selected else { return }
          table = result
        } catch {
          if !Task.isCancelled, self.selected == selected { self.error = collectionError(error) }
        }
      }
  }
  private func grid(_ result: TableResult) -> some View {
    let filtered = rows(result)
    return VStack(alignment: .leading) {
      HStack {
        TextField("Filter rows", text: $search).textFieldStyle(.roundedBorder)
        Picker("Column", selection: $filterColumn) {
          Text("All columns").tag(Int?.none)
          ForEach(result.columns.indices, id: \.self) { i in
            Text(result.columns[i]).tag(Optional(i))
          }
        }.labelsHidden()
      }
      HStack {
        Text("\(filtered.count) of \(result.rows.count) notes").font(.caption).foregroundStyle(
          .secondary)
        Spacer()
        if sort != nil { Button("Reset sort") { sort = nil } }
      }
      ScrollView(.horizontal) {
        ScrollView(.vertical) {
          LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
            Section {
              ForEach(filtered, id: \.path) { row in
                HStack(spacing: 0) {
                  if result.notices.isEmpty, !editable.isEmpty {
                    let changes = BaseCheckbox.choices(
                      path: row.path, body: indexedText[row.path] ?? "",
                      definition: snapshot?.source ?? "", columns: editable)
                    Menu("Edit checkbox", systemImage: "checkmark.square") {
                      ForEach(changes) { change in
                        Button(change.key + (change.checked ? " · true" : " · false")) {
                          pending = change
                        }
                      }
                    }.labelsHidden().frame(width: 48).disabled(changes.isEmpty)
                  }
                Button {
                  library.action = nil
                  library.navigate(row.path)
                } label: {
                  HStack(spacing: 0) {
                    ForEach(row.cells.indices, id: \.self) { i in
                      Text(verbatim: row.cells[i].isEmpty ? "—" : row.cells[i]).lineLimit(2)
                        .frame(width: 166, alignment: .leading).padding(8)
                    }
                  }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(row.path).accessibilityHint("Open " + row.path)
                }
                Divider()
              }
            } header: {
              HStack(spacing: 0) {
                if result.notices.isEmpty, !editable.isEmpty {
                  Color.clear.frame(width: 48, height: 1)
                }
                ForEach(result.columns.indices, id: \.self) { i in
                  Button {
                    if sort == i {
                      ascending.toggle()
                    } else {
                      sort = i
                      ascending = true
                    }
                  } label: {
                    HStack {
                      Text(result.columns[i]).bold()
                      if sort == i { Image(systemName: ascending ? "arrow.up" : "arrow.down") }
                    }.frame(width: 166, alignment: .leading).padding(8)
                  }.buttonStyle(.plain).accessibilityHint("Sort by " + result.columns[i])
                }
              }.background(.regularMaterial)
            }
          }
        }.frame(width: CGFloat(result.columns.count) * 182)
      }
      if filtered.isEmpty { Text("No matching notes").foregroundStyle(.secondary) }
    }
  }
}

struct BaseCheckbox: Identifiable {
  let id = UUID()
  let path: String
  let key: String
  let original: String
  let definition: String
  let checked: Bool

  static func choices(path: String, body: String, definition: String, columns: [String]) -> [Self] {
    guard !columns.isEmpty, let properties = try? Properties(body) else { return [] }
    return properties.fields.compactMap { field in
      guard field.kind == .checkbox, columns.contains(field.key) else { return nil }
      return Self(
        path: path, key: field.key, original: body, definition: definition,
        checked: field.value == "true")
    }
  }

  func save(in disk: VaultDisk, base: String) throws {
    var properties = try Properties(original)
    guard base.lowercased().hasSuffix(".base"), path.lowercased().hasSuffix(".md"),
      editableBaseColumns(source: definition).contains(key),
      let i = properties.fields.firstIndex(where: { $0.key == key && $0.kind == .checkbox }),
      properties.fields[i].value == (checked ? "true" : "false")
    else { throw VaultIssue("Unsupported table or property.") }
    properties.fields[i].value = checked ? "false" : "true"
    let replacement =
      try properties.rendered() + (original as NSString).substring(from: properties.length)
    let note = try disk.file(path)
    let config = try disk.file(base)
    var failure: NSError?
    var result: Result<Void, Error>?
    NSFileCoordinator().coordinate(
      readingItemAt: config.url, options: [], writingItemAt: note.url, options: .forReplacing,
      error: &failure
    ) { configURL, noteURL in
      result = Result {
        try config.validate(configURL)
        try note.validate(noteURL)
        guard !disk.hasDraft(path),
          try Data(contentsOf: configURL) == Data(definition.utf8),
          try Data(contentsOf: noteURL) == Data(original.utf8)
        else { throw NoteError.changed }
        try Data(replacement.utf8).write(to: noteURL, options: .atomic)
      }
    }
    try NoteFile.coordinated(result, error: failure)
  }
}
