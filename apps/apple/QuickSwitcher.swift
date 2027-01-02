import SwiftUI

extension VaultIndex {
  struct QuickResult {
    let path: String
    var alias: String?
  }

  func quickMatches(_ input: String) -> [String] {
    quickResults(input).map(\.path)
  }

  func quickResults(_ input: String) -> [QuickResult] {
    let query = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !query.isEmpty else { return documents.map { QuickResult(path: $0) } }
    let words = query.split(whereSeparator: \.isWhitespace)
    enum Rank: Int, CaseIterable {
      case exact, exactAlias, prefix, aliasPrefix, title, aliasText, folder
    }
    var groups = Rank.allCases.map { _ in [QuickResult]() }
    for path in documents {
      let folded = path.lowercased()
      let name = ((folded as NSString).lastPathComponent as NSString).deletingPathExtension
      var rank: Rank?
      var result = QuickResult(path: path)
      if name == query || folded == query {
        rank = .exact
      } else if name.hasPrefix(query) {
        rank = .prefix
      } else if name.contains(query) {
        rank = .title
      } else if words.allSatisfy({ folded.contains($0) }) {
        rank = .folder
      }
      if rank != .exact, let names = aliases[path] {
        for alias in names {
          let key = alias.lowercased()
          guard words.allSatisfy({ key.contains($0) || folded.contains($0) }),
            words.contains(where: { key.contains($0) })
          else { continue }
          let match: Rank =
            key == query ? .exactAlias : key.hasPrefix(query) ? .aliasPrefix : .aliasText
          if match.rawValue < (rank?.rawValue ?? groups.count) {
            rank = match
            result.alias = alias
          }
        }
      }
      if let rank { groups[rank.rawValue].append(result) }
    }
    return groups.flatMap { $0 }
  }
}

struct QuickSwitcher: View {
  @ObservedObject var library: Library
  let reference: Bool
  var split = false
  @State private var query = ""
  @State private var proposed: String?
  @State private var position = 0
  @FocusState private var focused: Bool

  private func choose(_ path: String) {
    library.action = nil
    if reference {
      library.reference = path
    } else if split {
      library.openBeside(path)
    } else {
      library.navigate(path)
    }
  }

  var body: some View {
    let results = library.index.quickResults(query)
    NavigationStack {
      VStack(spacing: 0) {
        HStack {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("Note name, alias or folder", text: $query)
            .textFieldStyle(.plain).focused($focused)
            .autocorrectionDisabled()
            .onSubmit { if results.indices.contains(position) { choose(results[position].path) } }
            .onKeyPress(.downArrow) {
              position = min(position + 1, max(0, results.count - 1))
              return .handled
            }
            .onKeyPress(.upArrow) {
              position = max(0, position - 1)
              return .handled
            }
        }.padding()
        if !reference, !split, results.isEmpty, let path = library.index.quickCreation(query) {
          Button("Create " + path, systemImage: "plus") { proposed = path }.padding(.bottom)
        }
        if let error = library.error { Text(error).foregroundStyle(.red) }
        Divider()
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(spacing: 2) {
              ForEach(results.indices, id: \.self) { i in
                let path = results[i].path
                Button {
                  choose(path)
                } label: {
                  Label {
                    VStack(alignment: .leading, spacing: 2) {
                      Text(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
                      if let alias = results[i].alias {
                        Text("Alias · \(alias)").font(.subheadline)
                      }
                      Text(path).font(.caption).foregroundStyle(.secondary)
                    }
                  } icon: {
                    Image(systemName: VaultIndex.icon(path)).foregroundStyle(.tint)
                  }
                  .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                  .background(
                    i == position ? Color.accentColor.opacity(0.15) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8)
                  )
                  .contentShape(Rectangle())
                }.buttonStyle(.plain).id(i)
              }
            }.padding(8)
          }
          .overlay { if results.isEmpty { ContentUnavailableView.search(text: query) } }
          .onChange(of: query) { _, _ in
            position = 0
            proxy.scrollTo(0, anchor: .top)
          }
          .onChange(of: position) { _, i in proxy.scrollTo(i) }
        }
      }
      .navigationTitle(reference ? "Choose reference" : split ? "Open in split" : "Quick switcher")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { library.action = nil } }
      }
    }
    .frame(minWidth: 300, minHeight: 360)
    .disabled(library.busy).interactiveDismissDisabled(library.busy)
    .confirmationDialog(
      "Create a note at the vault root?",
      isPresented: Binding(
        get: { proposed != nil }, set: { if !$0 { proposed = nil } }), presenting: proposed
    ) { path in
      Button("Create " + path) {
        library.create { disk in
          try disk.quickCreate(path)
          return try Library.createdNote(path, disk: disk)
        }
      }
    }
    .onAppear { focused = true }
  }
}

extension VaultDisk {
  func quickCreate(_ path: String) throws {
    let fresh = try VaultIndex(self, recoverDrafts: false)
    guard fresh.completeNoteNames, fresh.quickCreation(String(path.dropLast(3))) == path else {
      throw VaultIssue("Cannot confirm a unique name. Refresh the vault or use New note.")
    }
    try installNew(path, data: Data())
  }
}
