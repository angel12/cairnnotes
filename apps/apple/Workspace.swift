import SwiftUI
import UniformTypeIdentifiers

enum VaultAction: String, Identifiable {
  case note = "New note"
  case folder = "New folder"
  case move = "Rename or move"
  case trash = "Trash"
  case report = "Vault report"
  var id: String { rawValue }
}

@MainActor final class Library: ObservableObject {
  @Published var index = VaultIndex()
  @Published var root: URL?
  @Published var selection: String?
  @Published var search = ""
  @Published var dirty = false
  @Published var loading = false
  @Published var error: String?
  @Published var action: VaultAction?
  @Published var revision = UUID()
  @Published var anchor: String?
  @Published var busy = false
  var locked: Bool { dirty || busy || loading }
  let demo = URL.applicationSupportDirectory.appending(path: "Trail journal")
  private var scope: URL?
  deinit { scope?.stopAccessingSecurityScopedResource() }

  func open(_ url: URL, select preferred: String? = nil, report: Bool = false) {
    guard !locked else { return }
    loading = true
    let scoped = url.startAccessingSecurityScopedResource()
    let isDemo = url == demo
    Task {
      defer { loading = false }
      do {
        let result = try await Task.detached(priority: .userInitiated) {
          if isDemo && !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(
              at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(
              at: Bundle.main.resourceURL!.appending(path: "Vault"), to: url)
          }
          let disk = VaultDisk(root: url)
          var syncWarning: String?
          if isDemo {
            do {
              let store = SampleStore(
                file: try disk.file("Welcome.md"),
                state: url.deletingLastPathComponent().appending(path: "Welcome.yrs"))
              try store.resume()
            } catch { syncWarning = "Sample sync pending · " + error.localizedDescription }
          }
          var result = try VaultIndex(disk)
          if let syncWarning { result.warnings.append(syncWarning) }
          return result
        }.value
        scope?.stopAccessingSecurityScopedResource()
        scope = scoped ? url : nil
        root = url
        index = result
        search = ""
        anchor = nil
        let choices = [preferred, result.restored.first, "Welcome.md", index.paths.first].compactMap
        { $0 }
        selection = choices.first(where: index.paths.contains)
        revision = UUID()
        if report { action = .report }
      } catch {
        if scoped { url.stopAccessingSecurityScopedResource() }
        self.error = error.localizedDescription
      }
    }
  }

  func saved(path: String, body: String) {
    index.saved(path: path, body: body)
    index.drafts.removeAll { $0.path == path }
  }

  func navigate(_ path: String, fragment: String? = nil) {
    guard !locked else {
      error = "Save or discard changes before opening another note."
      return
    }
    search = ""
    anchor = fragment
    selection = path
  }

  func perform(_ work: @escaping @Sendable (VaultDisk) throws -> String?) {
    guard let root, !locked else { return }
    busy = true
    Task {
      do {
        let next = try await Task.detached(priority: .userInitiated) {
          try work(VaultDisk(root: root))
        }.value
        busy = false
        action = nil
        open(root, select: next)
      } catch {
        busy = false
        self.error = error.localizedDescription
      }
    }
  }
}

struct Workspace: View {
  @StateObject private var library = Library()
  @State private var picking = false
  var body: some View {
    NavigationSplitView {
      List(selection: $library.selection) {
        if library.search.isEmpty {
          if !library.index.drafts.isEmpty {
            Section("Recovered drafts") {
              ForEach(library.index.drafts, id: \.path) { draft in
                Button(draft.path) { library.navigate(draft.path) }
              }
            }
          }
          Section("Notes") {
            OutlineGroup(library.index.tree, children: \.children) { node in
              if node.children != nil {
                Label(node.label, systemImage: "folder").contextMenu {
                  Button("New note here") {
                    library.search = ""
                    prefix = node.id + "/"
                    library.action = .note
                  }
                }
              } else {
                row(node.id, label: node.label)
              }
            }
          }
        } else {
          Section("Search results") {
            ForEach(library.index.search(library.search), id: \.self) { path in
              row(path, label: path)
            }
          }
        }
      }
      .overlay { if library.loading { ProgressView("Opening vault…") } }
      .disabled(library.locked)
      .navigationTitle(library.root?.lastPathComponent ?? "Cairn")
      .searchable(text: $library.search, prompt: "Search names and text")
      .toolbar {
        Button("New note", systemImage: "square.and.pencil") { library.action = .note }
          .keyboardShortcut("n").disabled(library.locked || library.root == nil)
        Menu {
          Button("Open vault", systemImage: "folder") { picking = true }
          Button("Sample vault", systemImage: "mountain.2") { library.open(library.demo) }
          if let root = library.root {
            Divider()
            Button("New folder", systemImage: "folder.badge.plus") { library.action = .folder }
            Button("Refresh", systemImage: "arrow.clockwise") {
              library.open(root, select: library.selection)
            }.keyboardShortcut("r")
            Button("Trash", systemImage: "trash") { library.action = .trash }
            Button("Vault report", systemImage: "info.circle") { library.action = .report }
          }
        } label: {
          Label("Vault options", systemImage: "folder.badge.gearshape")
        }.disabled(library.locked)
      }
    } detail: {
      if let root = library.root, let path = library.selection, library.index.paths.contains(path) {
        NoteView(
          root: root, url: root.appending(path: path), path: path, library: library,
          sample: root == library.demo && path == "Welcome.md", dirty: $library.dirty
        )
        .id(library.revision.uuidString + path)
      } else {
        ContentUnavailableView(
          "Choose a note", systemImage: "mountain.2",
          description: Text("Open a folder or create a note to begin."))
      }
    }
    .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
      do { library.open(try result.get(), report: true) } catch {
        library.error = error.localizedDescription
      }
    }
    .task { if library.root == nil { library.open(library.demo) } }
    .sheet(item: $library.action, onDismiss: { prefix = "" }) { action in
      VaultSheet(
        library: library, action: action, name: action == .move ? library.selection ?? "" : prefix)
    }
    .alert(
      "Cairn",
      isPresented: Binding(
        get: { library.error != nil && library.action == nil }, set: { _ in library.error = nil })
    ) {
      Button("OK") {}
    } message: {
      Text(library.error ?? "")
    }
  }
  @State private var prefix = ""
  func row(_ path: String, label: String) -> some View {
    NavigationLink(value: path) { Label(label, systemImage: "doc.text") }
  }
}

struct VaultSheet: View {
  @ObservedObject var library: Library
  let action: VaultAction
  @State var name: String
  @State private var plan: MovePlan?
  @Environment(\.dismiss) var dismiss
  var body: some View {
    NavigationStack {
      Form {
        switch action {
        case .report:
          Text(
            "\(library.index.paths.count) notes · \(library.index.folders.count) folders · \(library.index.assets.count) other files"
          )
          Text("Only Markdown notes are edited. Hidden settings and plugin files stay untouched.")
          ForEach(library.index.warnings, id: \.self) { Text($0) }
        case .trash:
          if library.index.trash.isEmpty { Text("Trash is empty") }
          ForEach(library.index.trash) { entry in
            HStack {
              Text(entry.path)
              Spacer()
              Button("Restore") {
                library.perform { disk in
                  try disk.restore(entry)
                  return entry.path
                }
              }
            }
          }
        default:
          TextField("Folder/Name", text: $name).onSubmit { submit() }
          Text("Use / for nested folders. Missing folders will be created.").foregroundStyle(
            .secondary)
          if let plan {
            Text("Move to \(plan.to) and update links in \(plan.changes.count) files.")
            ForEach(plan.changes, id: \.path) { Text($0.path) }
          }
        }
        if let error = library.error { Text(error).foregroundStyle(.red) }
      }
      .formStyle(.grouped)
      .navigationTitle(action.rawValue)
      .onChange(of: name) { _, _ in
        plan = nil
        library.error = nil
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(action == .report || action == .trash ? "Done" : "Cancel") {
            library.error = nil
            dismiss()
          }
        }
        if action != .report && action != .trash {
          ToolbarItem(placement: .confirmationAction) {
            Button(action == .move ? (plan == nil ? "Review" : "Move") : "Create") { submit() }
              .disabled(name.isEmpty)
          }
        }
      }
    }
    .frame(minWidth: 300, minHeight: 320)
    .disabled(library.busy)
    .interactiveDismissDisabled(library.busy)
  }
  func submit() {
    if action == .move, plan == nil, let source = library.selection {
      do { plan = try library.index.plan(from: source, to: VaultDisk.notePath(name)) } catch {
        library.error = error.localizedDescription
      }
      return
    }
    let selected = library.selection
    library.perform { [plan, action, name] disk in
      if let plan {
        try disk.move(plan)
        return plan.to
      }
      if action == .folder {
        try disk.folder(name)
        return selected
      }
      let path = try VaultDisk.notePath(name)
      try disk.create(path)
      return path
    }
  }
}
