import SwiftUI

enum CollectionFile: String, CaseIterable {
  case canvas, base
  var title: String { self == .canvas ? "Canvas" : "Base" }
  var symbol: String { self == .canvas ? "rectangle.3.group" : "tablecells" }
  var seed: String {
    self == .canvas
      ? "{\"nodes\":[],\"edges\":[]}\n"
      : "views:\n  - type: table\n    name: Notes\n    order:\n      - file.name\n      - file.folder\n"
  }
  func create(_ name: String, in root: URL) throws -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.hasSuffix("/") else { throw VaultIssue("Enter a file name.") }
    let suffix = "." + rawValue
    let path = trimmed.lowercased().hasSuffix(suffix) ? trimmed : trimmed + suffix
    try VaultDisk(root: root).installNew(path, data: Data(seed.utf8))
    // Resolve the stored spelling of existing parents on case-insensitive volumes.
    let stored = root.appending(path: path).resolvingSymlinksInPath()
    return stored.pathComponents.suffix(path.split(separator: "/").count).joined(separator: "/")
  }
}

struct CollectionsView: View {
  @ObservedObject var library: Library
  let root: URL
  @State private var creating = false
  @State private var kind = CollectionFile.canvas
  @State private var name = ""
  @State private var error: String?
  private struct BoardPath: Identifiable { let id: String }
  @State private var canvas: BoardPath?
  private func show(_ path: String) {
    if path.lowercased().hasSuffix(".canvas") {
      canvas = BoardPath(id: path)
    } else {
      stack.append(path)
    }
  }
  @State private var stack = [String]()
  var body: some View {
    NavigationStack(path: $stack) {
      List {
        ForEach(CollectionFile.allCases, id: \.self) { type in
          Section(type.title) {
            let pending = Set(library.index.drafts.map(\.path))
            let files = Set(library.index.assets).union(pending).filter {
              $0.lowercased().hasSuffix("." + type.rawValue)
            }.sorted()
            if files.isEmpty { Text("No files yet").foregroundStyle(.secondary) }
            ForEach(files, id: \.self) { path in
              Button {
                show(path)
              } label: {
                Label(path, systemImage: pending.contains(path) ? "exclamationmark.arrow.circlepath" : type.symbol)
              }
            }
          }
        }
        DisclosureGroup("Create a file", isExpanded: $creating) {
          Picker("Format", selection: $kind) {
            ForEach(CollectionFile.allCases, id: \.self) { Text($0.title).tag($0) }
          }.pickerStyle(.segmented)
          TextField("Folder/Name", text: $name)
          Button("Create " + kind.title) {
            do {
              let path = try kind.create(name, in: root)
              if !library.index.assets.contains(path) { library.index.addAsset(path) }
              library.syncGeneration = UUID()
              name = ""
              error = nil
              creating = false
              show(path)
            } catch { self.error = error.localizedDescription }
          }.disabled(name.isEmpty)
          if let error { Text(error).foregroundStyle(.red) }
        }
      }.navigationTitle("Canvas and Bases")
        .toolbar { Button("Done") { library.action = nil } }
        .navigationDestination(for: String.self) { path in
          BasesView(library: library, root: root, path: path)
        }
        .sheet(item: $canvas) { item in
          NavigationStack { BoardView(library: library, root: root, path: item.id) }
            .frame(minWidth: 310, idealWidth: 820, minHeight: 410, idealHeight: 620)
        }
    }.frame(minWidth: 320, idealWidth: 840, minHeight: 440, idealHeight: 640)
  }
}
