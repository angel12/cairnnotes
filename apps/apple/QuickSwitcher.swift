import SwiftUI

extension VaultIndex {
  func quickMatches(_ input: String) -> [String] {
    let query = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !query.isEmpty else { return documents }
    let words = query.split(whereSeparator: \.isWhitespace)
    var exact: [String] = []
    var prefix: [String] = []
    var title: [String] = []
    var folder: [String] = []
    for path in documents {
      let folded = path.lowercased()
      guard words.allSatisfy({ folded.contains($0) }) else { continue }
      let name = ((folded as NSString).lastPathComponent as NSString).deletingPathExtension
      if name == query || folded == query {
        exact.append(path)
      } else if name.hasPrefix(query) {
        prefix.append(path)
      } else if name.contains(query) {
        title.append(path)
      } else {
        folder.append(path)
      }
    }
    return exact + prefix + title + folder
  }
}

struct QuickSwitcher: View {
  @ObservedObject var library: Library
  let reference: Bool
  @State private var query = ""
  @State private var position = 0
  @FocusState private var focused: Bool

  private func choose(_ path: String) {
    library.action = nil
    if reference { library.reference = path } else { library.navigate(path) }
  }

  var body: some View {
    let paths = library.index.quickMatches(query)
    NavigationStack {
      VStack(spacing: 0) {
        HStack {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("Note name or folder", text: $query)
            .textFieldStyle(.plain).focused($focused)
            .autocorrectionDisabled()
            .onSubmit { if paths.indices.contains(position) { choose(paths[position]) } }
            .onKeyPress(.downArrow) {
              position = min(position + 1, max(0, paths.count - 1))
              return .handled
            }
            .onKeyPress(.upArrow) {
              position = max(0, position - 1)
              return .handled
            }
        }.padding()
        Divider()
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(spacing: 2) {
              ForEach(paths.indices, id: \.self) { i in
                let path = paths[i]
                Button {
                  choose(path)
                } label: {
                  Label {
                    VStack(alignment: .leading, spacing: 2) {
                      Text(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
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
          .overlay { if paths.isEmpty { ContentUnavailableView.search(text: query) } }
          .onChange(of: query) { _, _ in
            position = 0
            proxy.scrollTo(0, anchor: .top)
          }
          .onChange(of: position) { _, i in proxy.scrollTo(i) }
        }
      }
      .navigationTitle(reference ? "Choose reference" : "Quick switcher")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { library.action = nil } }
      }
    }
    .frame(minWidth: 300, minHeight: 360)
    .onAppear { focused = true }
  }
}
