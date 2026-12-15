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
      .task {
        do {
          let loaded = try await Task.detached(priority: .userInitiated) {
            [index = library.index, root, path] in
            let bytes = try VaultDisk(root: root).file(path).read()
            guard let source = String(data: bytes, encoding: .utf8) else {
              throw VaultIssue("Expected UTF-8 YAML.")
            }
            return (try baseViews(source: source), source, index.baseInputs())
          }.value
          guard !Task.isCancelled else { return }
          snapshot = (loaded.1, loaded.2)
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
                Divider()
              }
            } header: {
              HStack(spacing: 0) {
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
