import SwiftUI

/// Composition publishes one new file. Neither source ever needs a compensating write.
struct NoteComposition: Identifiable, Sendable {
  let id = UUID()
  let path: String
  let source: String
  let selection: NSRange
  let siblings: [String: String]

  init(path: String, source: String, selection: NSRange, index: VaultIndex) {
    self.path = path
    self.source = source
    self.selection = selection
    let parent = (path as NSString).deletingLastPathComponent
    siblings = index.text.filter { other, _ in
      other != path && other.lowercased().hasSuffix(".md")
        && (other as NSString).deletingLastPathComponent.utf8.elementsEqual(parent.utf8)
    }
  }

  func destination(_ name: String) throws -> String {
    let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
    // A combining mark can join a slash into one Swift Character.
    guard !title.isEmpty, title.unicodeScalars.first != ".",
      !title.unicodeScalars.contains(where: { "/#%[]\\:<>|?*".unicodeScalars.contains($0) }),
      VaultDisk.acceptsPath(title)
    else { throw VaultIssue("Choose a plain note name.") }
    let leaf = title.lowercased().hasSuffix(".md") ? title : title + ".md"
    let parent = (path as NSString).deletingLastPathComponent
    return parent.isEmpty ? leaf : parent + "/" + leaf
  }

  func output(appending other: String?) throws -> String {
    guard let other else {
      guard selection.length > 0, let range = Range(selection, in: source) else {
        throw VaultIssue("Select text in the editor first.")
      }
      return String(source[range])
    }
    guard let second = siblings[other] else { throw NoteError.changed }
    guard second.first != "\u{feff}",
      second.prefix(while: { !$0.isNewline }).trimmingCharacters(in: .whitespaces) != "---"
    else { throw VaultIssue("Choose a second note without frontmatter.") }
    let newline =
      source.first(where: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }).map(String.init) ?? "\n"
    return source + newline + newline + second
  }

  func publish(_ disk: VaultDisk, name: String, appending other: String?) throws -> String {
    let target = try destination(name)
    let output = try output(appending: other)
    try disk.installNew(target, data: Data(output.utf8), createParents: false) {
      let url = try disk.file(target).url
      let entries = try FileManager.default.contentsOfDirectory(
        atPath: url.deletingLastPathComponent().path)
      var warnings: [String] = []
      let targetKey = linkKey(path: target)
      let leafKey = linkKey(path: url.lastPathComponent)
      let drafts = disk.drafts(warnings: &warnings)
      guard !disk.hasDraft(target),
        !drafts.contains(where: { linkKey(path: $0.path) == targetKey }),
        !entries.contains(where: { linkKey(path: $0) == leafKey })
      else { throw VaultIssue("Choose a name without an existing file or draft.") }
      guard try disk.file(path).read() == Data(source.utf8) else { throw NoteError.changed }
      if let other, let second = siblings[other] {
        guard try disk.file(other).read() == Data(second.utf8) else { throw NoteError.changed }
      }
    }
    return output
  }
}

struct CompositionSheet: View {
  let plan: NoteComposition
  @ObservedObject var library: Library
  let root: URL
  @State private var name = ""
  @State private var other: String?
  @State private var preview: String?
  @State private var issue: String?
  @State private var saving = false
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        Section("Contents") {
          Picker("Copy into new note", selection: $other) {
            Text("Selected text").tag(String?.none)
            ForEach(plan.siblings.keys.sorted(), id: \.self) { path in
              Text("Merge with " + path).tag(Optional(path))
            }
          }
          TextField("New note name", text: $name)
          Text(
            "Creates a copy in the same folder. Original notes stay in place. Links are copied literally. Reusing a name from another folder can redirect existing links or make them ambiguous."
          )
          .font(.footnote)
        }
        Section("Preview") {
          if let preview {
            Text(verbatim: String(preview.prefix(2000))).textSelection(.enabled)
            if preview.count > 2000 { Text("Showing the first 2,000 characters.") }
          } else {
            Text(
              other == nil
                ? "Select text before opening this sheet or choose a note to merge."
                : "Choose a second note without frontmatter.")
          }
          if let issue { Text(issue).foregroundStyle(.red) }
        }
      }.formStyle(.grouped).disabled(saving)
        .navigationTitle("Compose a copy")
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }.disabled(saving)
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Create") { create() }
              .disabled(
                saving || library.locked || library.dirty || (try? plan.destination(name)) == nil
                  || preview == nil)
          }
        }
    }.frame(minWidth: 310, idealWidth: 500, minHeight: 360, idealHeight: 520)
      .onChange(of: other, initial: true) { _, next in
        issue = nil
        preview = try? String(plan.output(appending: next).prefix(2001))
      }
      .interactiveDismissDisabled(saving)
  }

  private func create() {
    guard !saving else { return }
    saving = true
    Task { [name, other] in
      defer { saving = false }
      do {
        let target = try plan.destination(name)
        let account = try SyncIdentity.account(root)
        let reservation = VaultReservation(account)
        await reservation.acquire()
        defer { reservation.release() }
        guard library.root == root, library.selection == plan.path, !library.locked,
          !library.dirty, !library.needsSyncReload(account)
        else { throw NoteError.changed }
        try SavedPair.requireInkAccess(root, path: target)
        let body = try await Task.detached { [plan, root] in
          try plan.publish(VaultDisk(root: root), name: name, appending: other)
        }.value
        guard library.root == root else { return }
        library.addRecoveredNote(target, body: body)
        library.syncGeneration = UUID()
        dismiss()
        if !library.locked && !library.dirty && library.selection == plan.path {
          library.navigate(target)
        }
      } catch { issue = error.localizedDescription }
    }
  }
}
