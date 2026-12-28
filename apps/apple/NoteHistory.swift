import SwiftUI

struct NoteVersion: Identifiable, Sendable {
  let id: String
  let date: Date
  let size: Int
}

extension VaultDisk {
  private static let historyLock = NSLock()
  private var history: URL { recovery.appending(path: "Versions") }

  private func versions() throws -> [NoteVersion] {
    let fm = FileManager.default
    guard fm.fileExists(atPath: history.path) else { return [] }
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
    return try fm.contentsOfDirectory(at: history, includingPropertiesForKeys: Array(keys))
      .compactMap { url -> NoteVersion? in
        guard url.pathExtension == "version" else { return nil }
        let info = try url.resourceValues(forKeys: keys)
        guard info.isRegularFile == true, let date = info.contentModificationDate,
          let size = info.fileSize else { throw NoteError.unsafePath }
        return NoteVersion(id: url.lastPathComponent, date: date, size: size)
      }.sorted { $0.date > $1.date }
  }

  func versions(_ path: String) throws -> [NoteVersion] {
    let prefix = Self.digest(Data(path.utf8)) + "-"
    return try Self.historyLock.withLock { try versions().filter { $0.id.hasPrefix(prefix) } }
  }

  func contents(_ version: NoteVersion, path: String) throws -> Data {
    guard version.size <= 4 * 1024 * 1024,
      try versions(path).contains(where: { $0.id == version.id })
    else { throw VaultIssue("This version is no longer available.") }
    let bytes = try Data(contentsOf: history.appending(path: version.id))
    guard version.id == Self.digest(Data(path.utf8)) + "-" + Self.digest(bytes) + ".version",
      String(data: bytes, encoding: .utf8) != nil
    else { throw VaultIssue("This version is damaged.") }
    return bytes
  }

  // Called inside the coordinated replacement after verifying the old bytes.
  private func retain(_ bytes: Data, path: String) throws {
    guard bytes.count <= 4 * 1024 * 1024 else { return }
    try Self.historyLock.withLock {
      try prepareState()
      try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
      let prefix = Self.digest(Data(path.utf8)) + "-"
      let id = prefix + Self.digest(bytes) + ".version"
      try Self.writePrivately(bytes, to: history.appending(path: id))
      var count = 1, total = bytes.count, perNote = 1
      for item in try versions() where item.id != id {
        let same = item.id.hasPrefix(prefix)
        if count >= 256 || total + item.size > 64 * 1024 * 1024 || (same && perNote >= 20) {
          try FileManager.default.removeItem(at: history.appending(path: item.id))
        } else {
          count += 1
          total += item.size
          if same { perNote += 1 }
        }
      }
    }
  }

  func saveNote(_ path: String, data: Data, expecting original: Data) throws {
    let target = try file(path)
    guard FileManager.default.fileExists(atPath: target.url.path) else { throw NoteError.changed }
    try target.replace(data, expecting: original) {
      if data != original { try retain(original, path: path) }
    }
  }

  func restore(_ version: NoteVersion, path: String, expecting original: Data) throws {
    let bytes = try contents(version, path: path)
    guard original.count <= 4 * 1024 * 1024, !hasDraft(path) else {
      throw VaultIssue("Resolve drafts first. Restore supports notes up to 4 MiB.")
    }
    try saveNote(path, data: bytes, expecting: original)
  }
}

struct NoteHistory: View {
  @ObservedObject var library: Library
  let disk: VaultDisk
  let path: String
  let original: Data
  @State private var entries: [NoteVersion] = []
  @State private var selected: NoteVersion?
  @State private var preview = ""
  @State private var failure: String?
  @State private var confirm = false

  var body: some View {
    NavigationStack {
      List {
        if let failure { Text(failure).foregroundStyle(.red) }
        if entries.isEmpty { Text("No previous local saves for this path.") }
        ForEach(entries) { item in
          Button {
            do {
              preview = String(decoding: try disk.contents(item, path: path), as: UTF8.self)
              selected = item
              failure = nil
            } catch {
              selected = nil
              preview = ""
              failure = error.localizedDescription
            }
          } label: {
            HStack {
              Text(item.date.formatted(date: .abbreviated, time: .standard))
              Spacer()
              Text(item.size.formatted(.byteCount(style: .file)))
              if selected?.id == item.id { Image(systemName: "checkmark") }
            }
          }
        }
        if selected != nil {
          Section("Preview") { Text(verbatim: preview).textSelection(.enabled) }
        }
      }
      .navigationTitle("Local versions")
      .toolbar {
        Button("Done") { library.action = nil }
        Button("Restore…") { confirm = true }.disabled(selected == nil || library.locked)
      }
      .confirmationDialog("Replace the current note and keep its previous contents?",
        isPresented: $confirm, titleVisibility: .visible) {
        Button("Restore version", role: .destructive) {
          guard let selected, library.root == disk.root, library.selection == path,
            !library.dirty, !library.locked else { return }
          do {
            try SavedPair.requireInkAccess(disk.root, path: path)
            library.action = nil
            library.perform { [path, original] disk in
              try disk.restore(selected, path: path, expecting: original)
              return path
            }
          } catch { failure = error.localizedDescription }
        }
      }
      .task {
        do { entries = try disk.versions(path) } catch { failure = error.localizedDescription }
      }
    }.frame(minWidth: 310, idealWidth: 600, minHeight: 360, idealHeight: 550)
  }
}
