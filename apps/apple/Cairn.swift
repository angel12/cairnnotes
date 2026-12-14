import SwiftUI
import UniformTypeIdentifiers

@main struct Cairn: App {
  var body: some Scene {
    WindowGroup { Workspace().tint(.teal) }
  }
}

struct NoteView: View {
  let root: URL
  let url: URL
  let path: String
  @ObservedObject var library: Library
  private var disk: VaultDisk { VaultDisk(root: root) }
  private var file: NoteFile { NoteFile(root: root, url: url) }
  let sample: Bool
  @Binding var dirty: Bool
  @State private var original: Data?
  @State private var bodyText = ""
  @State private var status = "Opening…"
  private var busy: Bool { library.busy }
  @State private var confirmTrash = false
  @State private var links: [NoteLink] = []
  @State private var previewImage: String?
  @State private var showingTables = false
  @State private var tables: [[[String]]] = []
  private var images: [String] {
    var seen = Set<String>()
    return links.filter(\.embed).compactMap { library.index.target($0, from: path) }.filter {
      VaultIndex.isImage($0) && seen.insert($0).inserted
    }
  }
  @StateObject private var editor = EditorSession()
  @AppStorage("editorMode") private var mode = EditorMode.formatted
  private var stateFile: URL {
    url.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Welcome.yrs")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SourceEditor(
        text: Binding(get: { bodyText }, set: update),
        editable: !busy && !library.loading && original != nil,
        session: editor, mode: mode
      )
      .padding(.horizontal, 12)
      if mode == .formatted && !images.isEmpty {
        ScrollView(.horizontal) {
          HStack {
            ForEach(images, id: \.self) { name in
              Button {
                previewImage = name
              } label: {
                LocalImage(disk: disk, path: name).frame(height: 76).clipShape(
                  RoundedRectangle(cornerRadius: 6))
              }
              .buttonStyle(.plain)
            }
          }.padding(.horizontal)
        }.frame(height: 84)
      }
      Divider()
      Label(status, systemImage: "internaldrive").font(.caption).foregroundStyle(.secondary)
        .padding()
    }
    .navigationTitle(String(url.lastPathComponent.dropLast(3)))
    .navigationBarBackButtonHiddenOnMobile(dirty || busy)
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Menu {
          Picker("Editor mode", selection: $mode) {
            Label("Source", systemImage: "chevron.left.forwardslash.chevron.right")
              .tag(EditorMode.source)
            Label("Formatted", systemImage: "textformat").tag(EditorMode.formatted)
          }
          .pickerStyle(.inline)
          Divider()
          Button("Save", systemImage: "square.and.arrow.down") { save() }
            .keyboardShortcut("s")
            .disabled(!dirty || busy)
          if sample {
            Button("Sync sample", systemImage: "arrow.triangle.2.circlepath") {
              Task { await sync() }
            }
            .disabled(original == nil || busy || dirty)
          }
          Divider()
          Button("New note", systemImage: "square.and.pencil") { library.action = .note }.disabled(
            library.locked)
          Button("Rename or move", systemImage: "folder") { library.action = .move }.disabled(
            library.locked)
          Button("Paste image", systemImage: "photo") {
            if let bytes = CairnTextView.clipboardImage() {
              paste(bytes)
            } else {
              status = "Copy an image first."
            }
          }.disabled(busy || original == nil)
          if bodyText.contains("|") {
            Button("View tables", systemImage: "tablecells") {
              tables = markdownTables(source: bodyText)
              if tables.isEmpty {
                status = "No Markdown tables found."
              } else {
                showingTables = true
              }
            }
          }
          Menu("Links", systemImage: "link") {
            ForEach(links, id: \.start) { link in Button(link.target) { follow(link) } }
          }.disabled(links.isEmpty)
          let incoming = library.index.backlinks(path)
          Menu("Backlinks (\(incoming.count))", systemImage: "arrow.uturn.backward") {
            ForEach(incoming, id: \.self) { name in Button(name) { library.navigate(name) } }
          }.disabled(incoming.isEmpty || library.locked)
          Button("Move to Trash", systemImage: "trash", role: .destructive) { confirmTrash = true }
            .disabled(library.locked)
          if dirty {
            Divider()
            Button("Discard changes", systemImage: "trash", role: .destructive) {
              read(discard: true)
            }
            .disabled(busy)
          }
        } label: {
          Label("Note options", systemImage: "line.3.horizontal")
        }
        .menuIndicator(.hidden)
      }
    }
    .sheet(isPresented: $showingTables) { TableViewer(tables: tables) }
    .onAppear {
      if original == nil { read() }
      editor.view.pasteImage = paste
      editor.view.activate = activate
    }
    .onDisappear {
      editor.view.pasteImage = nil
      editor.view.activate = nil
    }
    .onChange(of: library.anchor, initial: true) { _, fragment in
      if let fragment {
        DispatchQueue.main.async {
          editor.reveal(fragment, in: bodyText)
          library.anchor = nil
        }
      }
    }
    .confirmationDialog("Move this note to Trash?", isPresented: $confirmTrash) {
      Button("Move to Trash", role: .destructive) {
        library.perform { disk in
          try disk.trash(path)
          return nil
        }
      }
    }
    .sheet(isPresented: Binding(get: { previewImage != nil }, set: { _ in previewImage = nil })) {
      if let previewImage {
        NavigationStack {
          LocalImage(disk: disk, path: previewImage).padding().navigationTitle(previewImage)
            .toolbar { Button("Done") { self.previewImage = nil } }
        }.frame(minWidth: 300, minHeight: 320)
      }
    }
  }

  func activate(_ offset: Int) -> Bool {
    guard mode == .formatted, !busy, !library.loading else { return false }
    if let link = links.first(where: { offset >= $0.start && offset < $0.start + $0.length }) {
      follow(link)
      return true
    }
    let source = bodyText as NSString
    if source.length >= 3, offset >= 0, offset < source.length {
      let near = source.substring(
        with: NSRange(
          location: max(0, offset - 2), length: min(5, source.length - max(0, offset - 2))))
      if near.contains("["), near.contains("]") {
        for span in markdownSpans(source: bodyText)
        where offset >= span.start && offset < span.start + span.length {
          if case .task(let checked) = span.style {
            editor.insert(
              checked ? " " : "x", at: NSRange(location: Int(span.start) + 1, length: 1))
            return true
          }
        }
      }
    }
    return false
  }

  func follow(_ link: NoteLink) {
    guard let target = library.index.target(link, from: path) else {
      status = "Missing or ambiguous · " + link.target
      return
    }
    if VaultIndex.isImage(target) {
      previewImage = target
      return
    }
    let fragment = link.target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
      .dropFirst().first.map(String.init)
    library.navigate(target, fragment: fragment)
  }

  func paste(_ bytes: Data) {
    guard !busy, original != nil else { return }
    do {
      let embed = try disk.paste(bytes, beside: path)
      let name = String(embed.dropFirst(3).dropLast(2))
      library.index.assets.append(
        ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name))
      editor.insert(embed)
    } catch { status = error.localizedDescription }
  }

  func update(_ value: String) {
    guard let original else { return }
    bodyText = value
    links = noteLinks(source: value)
    dirty = Data(value.utf8) != original
    do {
      if dirty {
        try disk.checkpoint(value, path: path, original: original)
        status = "Unsaved · draft protected"
      } else {
        try disk.clear(path)
        status = "Saved locally"
      }
    } catch { status = "Draft recovery unavailable · " + error.localizedDescription }
  }

  func read(discard: Bool = false) {
    do {
      let data = try file.read()
      guard let text = String(data: data, encoding: .utf8) else { throw NoteError.invalidText }
      if discard {
        try disk.clear(path)
        library.saved(path: path, body: text)
      }
      original = data
      if let draft = library.index.drafts.first(where: { $0.path == path }), !discard {
        guard try disk.recover(draft) == path else {
          library.open(root, select: path)
          return
        }
        bodyText = draft.body
      } else {
        bodyText = text
      }
      dirty = Data(bodyText.utf8) != data
      links = noteLinks(source: bodyText)
      status =
        dirty
        ? "Recovered draft · save or discard" : sample ? "Sample · saved locally" : "Local only"
    } catch { status = error.localizedDescription }
  }

  func save() {
    do {
      try replace(Data(bodyText.utf8))
      status = "Saved locally"
    } catch NoteError.changed {
      do {
        let copy =
          (path as NSString).deletingPathExtension + " recovered "
          + String(UUID().uuidString.prefix(8)) + ".md"
        try disk.create(copy, data: Data(bodyText.utf8))
        try disk.clear(path)
        dirty = false
        library.open(root, select: copy)
        library.error =
          "Another editor changed the original. Your edits were saved separately in " + copy
      } catch { status = error.localizedDescription }
    } catch { status = error.localizedDescription }
  }

  func replace(_ data: Data) throws {
    guard let original else { throw NoteError.unavailable }
    try file.replace(data, expecting: original)
    self.original = data
    dirty = false
    let saved = String(decoding: data, as: UTF8.self)
    library.saved(path: path, body: saved)
    links = noteLinks(source: saved)
    try disk.clear(path)
  }

  func sync() async {
    library.busy = true
    defer { library.busy = false }
    do {
      let state =
        FileManager.default.fileExists(atPath: stateFile.path)
        ? stateFile : Bundle.main.url(forResource: "Welcome", withExtension: "yrs")!
      let local = try edit(state: Data(contentsOf: state), body: bodyText, name: "Welcome.md")
      let result = try await SampleSync.exchange(
        local, server: URL(string: "http://127.0.0.1:47391")!)
      try replace(Data(result.body.utf8))
      bodyText = result.body
      try result.bytes.write(to: stateFile, options: .atomic)
      status = "Sample synced"
    } catch { status = error.localizedDescription }
  }
}

extension View {
  @ViewBuilder func navigationBarBackButtonHiddenOnMobile(_ hidden: Bool) -> some View {
    #if os(iOS)
      navigationBarBackButtonHidden(hidden)
    #else
      self
    #endif
  }
}
