import PDFKit
import SwiftUI

struct CapturedFile: Sendable {
  let name: String
  let bytes: Data

  static func read(_ url: URL) throws -> Self {
    guard url.isFileURL else { throw NoteError.unsafePath }
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let bytes: Data
    do {
      bytes = try NoteFile(root: url.deletingLastPathComponent(), url: url).read(
        limit: InkDocument.byteLimit)
    } catch NoteError.tooLarge { throw VaultIssue("Choose a file up to 16 MiB.") }
    guard !bytes.isEmpty else { throw VaultIssue("The file is empty.") }
    return Self(name: url.lastPathComponent, bytes: bytes)
  }

  func install(_ disk: VaultDisk, note: String, settings: CaptureSettings) throws -> (
    String, String
  ) {
    guard !bytes.isEmpty, bytes.count <= InkDocument.byteLimit else {
      throw VaultIssue("Use a nonempty attachment up to 16 MiB.")
    }
    guard !name.contains("/"), VaultDisk.acceptsPath(name),
      !["md", "canvas", "base", "cairnink"].contains((name as NSString).pathExtension.lowercased())
    else { throw VaultIssue("Choose an attachment, not a vault document.") }
    let ext = (name as NSString).pathExtension
    let stem = (name as NSString).deletingPathExtension
    let first = try settings.attachmentPath(name, beside: note)
    let parent = try disk.file(first).url.deletingLastPathComponent()
    let existing: Set<String>
    do {
      existing = Set(
        try FileManager.default.contentsOfDirectory(atPath: parent.path).map { linkKey(path: $0) })
    } catch CocoaError.fileReadNoSuchFile { existing = [] }
    for i in 1...100 {
      let candidate = i == 1 ? name : stem + " \(i)" + (ext.isEmpty ? "" : "." + ext)
      guard !existing.contains(linkKey(path: candidate)) else { continue }
      let path = try settings.attachmentPath(candidate, beside: note)
      let target = settings.attachment == "./" ? candidate : "/" + path
      let link = "![[" + target + "]]"
      guard target == target.trimmingCharacters(in: .whitespacesAndNewlines),
        let parsed = noteLinks(source: link).first, parsed.target == target,
        parsed.length == link.utf16.count
      else { throw VaultIssue("Rename the attachment or folder to use a plain filename.") }
      do {
        try disk.installNew(path, data: bytes, checkFolderCase: true)
        return (path, link)
      } catch CocoaError.fileWriteFileExists { continue }
    }
    throw VaultIssue("Too many files with that name.")
  }
}

extension VaultDisk {
  // Folder identity distinguishes case-sensitive siblings and accepts aliases on
  // case-insensitive volumes. Never infer share membership from folded names alone.
  func checkAttachmentScope(note: String, target: String, folder: String) throws {
    guard !folder.isEmpty else { return }
    let count = folder.split(separator: "/").count
    let shared = try file(folder).url
    func inside(_ path: String) throws -> Bool {
      let pieces = path.split(separator: "/")
      guard pieces.count > count else { return false }
      let ancestor = pieces.prefix(count).joined(separator: "/")
      if ancestor.utf8.elementsEqual(folder.utf8) { return true }
      let candidate = try file(ancestor).url
      if let a = Self.folderIdentity(candidate), let b = Self.folderIdentity(shared) {
        return a == b
      }
      guard linkKey(path: ancestor) != linkKey(path: folder) else {
        throw VaultIssue("Use the exact spelling of the shared folder.")
      }
      return false
    }
    guard try inside(note) == inside(target) else {
      throw VaultIssue("Keep the attachment in the same sync share as the note.")
    }
  }
}

extension Library {
  func attachmentSettings(for note: String) throws -> CaptureSettings {
    guard let root else { throw NoteError.changed }
    let target = try capture.attachmentPath("attachment.png", beside: note)
    if capture.attachment != "./" {
      for entry in try SavedPair.read(root) where !entry.folder.isEmpty {
        try VaultDisk(root: root).checkAttachmentScope(
          note: note, target: target, folder: entry.folder)
      }
    }
    try SavedPair.requireInkAccess(root, path: target)
    return capture
  }
}

struct PDFLocation: Identifiable {
  let path: String
  let page: Int
  var id: String { path + "#page=" + String(page) }
  func open(_ data: Data) throws -> PDFDocument {
    guard let pdf = PDFDocument(data: data), !pdf.isLocked, page <= pdf.pageCount else {
      throw VaultIssue("Check the page number and that this PDF is readable and unlocked.")
    }
    return pdf
  }
  init(path: String, fragment: String?) throws {
    self.path = path
    guard let fragment, !fragment.isEmpty else {
      page = 1
      return
    }
    guard fragment.hasPrefix("page="), let number = Int(fragment.dropFirst(5).prefix { $0 != "&" }),
      number > 0
    else { throw VaultIssue("Use #page= followed by a positive page number.") }
    page = number
  }
}

struct PDFReader: View {
  let disk: VaultDisk
  let location: PDFLocation
  @State private var document: PDFDocument?
  @State private var error: String?
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Group {
        if let document {
          PageView(document: document, page: location.page)
        } else if let error {
          ContentUnavailableView("PDF unavailable", systemImage: "doc", description: Text(error))
        } else {
          ProgressView()
        }
      }.navigationTitle((location.path as NSString).lastPathComponent)
        .toolbar { Button("Done") { dismiss() } }
    }.frame(minWidth: 300, minHeight: 350)
      .task {
        do {
          let data = try await Task.detached { [disk, location] in
            try disk.file(location.path).read(limit: 64 * 1024 * 1024)
          }.value
          document = try location.open(data)
        } catch NoteError.tooLarge {
          self.error = "Choose a PDF up to 64 MiB."
        } catch { self.error = error.localizedDescription }
      }
  }
}

private struct PageView {
  let document: PDFDocument
  let page: Int
  func make() -> PDFView {
    let view = PDFView()
    view.autoScales = true
    view.document = document
    if let target = document.page(at: page - 1) { view.go(to: target) }
    return view
  }
}
#if os(macOS)
  extension PageView: NSViewRepresentable {
    func makeNSView(context: Context) -> PDFView { make() }
    func updateNSView(_ view: PDFView, context: Context) {}
  }
#else
  extension PageView: UIViewRepresentable {
    func makeUIView(context: Context) -> PDFView { make() }
    func updateUIView(_ view: PDFView, context: Context) {}
  }
#endif

struct OpenNoteRequest: Identifiable {
  let id = UUID()
  let root: URL
  let path: String
  init?(_ url: URL, root: URL, index: VaultIndex) {
    guard url.absoluteString.utf8.count <= 4096,
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme == "cairnnotes", parts.host == "open", parts.path.isEmpty,
      parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
      let items = parts.queryItems, items.count == 1, items.first?.name == "file",
      let path = items.first?.value, VaultDisk.acceptsPath(path),
      !path.contains("%"), index.paths.contains(where: { $0.utf8.elementsEqual(path.utf8) }),
      index.text[path] != nil
    else { return nil }
    self.root = root
    self.path = path
  }
}

struct OpenNoteHandler: ViewModifier {
  @ObservedObject var library: Library
  @State private var request: OpenNoteRequest?
  func body(content: Content) -> some View {
    content.onOpenURL { url in
      guard !library.locked, !library.dirty, library.action == nil, !library.noteSheetOpen,
        request == nil, let root = library.root
      else { return }
      request = OpenNoteRequest(url, root: root, index: library.index)
      if request == nil {
        library.error = "Only existing Markdown notes in this vault can be opened."
      }
    }.alert(item: $request) { target in
      Alert(
        title: Text("Open note in " + target.root.lastPathComponent + "?"),
        message: Text(verbatim: target.path),
        primaryButton: .default(Text("Open")) {
          guard library.root == target.root, !library.locked, !library.dirty,
            library.action == nil, !library.noteSheetOpen, library.index.text[target.path] != nil
          else { return }
          library.navigate(target.path)
        }, secondaryButton: .cancel())
    }
  }
}
