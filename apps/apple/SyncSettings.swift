import CryptoKit
import Security
import SwiftUI

struct SavedPair: Codable {
  let pair: SyncPair
  let folder: String

  private static func query(_ root: URL) throws -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "com.cairnnotes.private-sync.v1",
      kSecAttrAccount as String: try SyncIdentity.account(root),
    ]
  }

  static func read(_ root: URL) throws -> SavedPair? {
    var attributes = try query(root)
    attributes[kSecReturnData as String] = true
    var value: CFTypeRef?
    let status = SecItemCopyMatching(attributes as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = value as? Data else {
      throw VaultIssue("Cannot read this device’s Keychain.")
    }
    let saved = try JSONDecoder().decode(Self.self, from: data)
    try updateScopes(root, saved.folder)
    return saved
  }

  private static var registry: URL {
    URL.applicationSupportDirectory.appending(path: "SyncScopes.json")
  }

  private static func updateScopes(_ root: URL, _ folder: String?) throws {
    let url = registry
    var scopes =
      FileManager.default.fileExists(atPath: url.path)
      ? try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url)) : [:]
    let account = try SyncIdentity.account(root)
    let prior = scopes.removeValue(forKey: account)
    if let folder {
      let path = linkKey(
        path: root.appending(path: folder).resolvingSymlinksInPath().standardizedFileURL.path)
      guard
        !scopes.values.contains(where: {
          path == $0 || path.hasPrefix($0 + "/") || $0.hasPrefix(path + "/")
        })
      else {
        throw VaultIssue("This folder overlaps another connected vault. Disconnect it first.")
      }
      if prior == path { return }
      scopes[account] = path
    }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(scopes).write(to: url, options: .atomic)
  }

  func save(_ root: URL) throws {
    guard try Self.read(root) == nil else {
      throw VaultIssue("This vault is already paired. Reopen Private sync.")
    }
    try Self.updateScopes(root, folder)
    var attributes = try Self.query(root)
    attributes[kSecValueData as String] = try JSONEncoder().encode(self)
    attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(attributes as CFDictionary, nil)
    if status != errSecSuccess {
      if status != errSecDuplicateItem { try? Self.updateScopes(root, nil) }
      throw VaultIssue("Cannot save pairing in Keychain (\(status)).")
    }
  }

  static func remove(_ root: URL) throws {
    let status = SecItemDelete(try query(root) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw VaultIssue("Could not disconnect Keychain credentials.")
    }
    try updateScopes(root, nil)
  }
}

struct SyncSettings: View {
  @ObservedObject var library: Library
  let root: URL
  @State private var code = ""
  @State private var scope = ""
  @State private var saved: SavedPair?
  @State private var engine: VaultSync?
  @State private var preview: SyncPreview?
  @State private var selected: SyncPlan?
  @State private var deletes = false
  @State private var message = "Sync paused · preview to connect"
  @State private var error: String?
  @State private var confirm = false
  @State private var canReset = false
  @State private var reset = false
  @State private var disconnect = false
  @State private var ready = false

  private var configuration: SyncPair? { saved?.pair ?? (try? SyncPair(code: code)) }
  var body: some View {
    NavigationStack {
      Form {
        Section("Connection") {
          if saved == nil {
            SecureField("Paste device pairing code", text: $code)
              .autocorrectionDisabled()
            Picker("Share", selection: $scope) {
              Text("Entire vault").tag("")
              ForEach(library.index.folders.sorted(), id: \.self) { Text($0).tag($0) }
            }
            Text(
              "Use one sync service per folder. Keep the recovery key offline. A pairing code grants access to the share."
            )
            .font(.caption)
          } else {
            LabeledContent("Folder", value: scope.isEmpty ? "Entire vault" : scope)
            Button("Disconnect device", role: .destructive) { disconnect = true }
          }
          if let configuration {
            LabeledContent("Server", value: configuration.server.absoluteString)
            LabeledContent("Share ID", value: configuration.share).font(.caption)
          }
        }
        Section("Manual sync") {
          Toggle("Publish locally missing files as deletions", isOn: $deletes)
            .onChange(of: deletes) { _, _ in
              preview = nil
              selected = nil
            }
          Text(
            deletes
              ? "Review every deletion. Unavailable files can look deleted."
              : "Missing local files will be downloaded again."
          )
          .font(.caption)
          Button(saved == nil ? "Pair and preview" : "Preview changes") { inspect() }
            .disabled(configuration == nil || !ready)
          if library.busy { ProgressView(message) } else { Text(message) }
          if let error { Text(error).foregroundStyle(.red) }
          if canReset {
            Button("Discard pending sync…", role: .destructive) { reset = true }
              .confirmationDialog(
                "Keep local files and server history, clear pending transfers and restart from the last installed revision?",
                isPresented: $reset, titleVisibility: .visible
              ) {
                Button("Discard pending sync", role: .destructive) {
                  guard let engine else { return }
                  perform("Clearing pending sync…") {
                    try await engine.discardPendingWork()
                    preview = nil
                    selected = nil
                    canReset = false
                    message = "Pending sync cleared · preview again"
                  }
                }
              }
          }
        }
        if let selected {
          Section("Pending changes") {
            ForEach(
              Array((selected.warnings + (preview?.notices ?? [])).enumerated()), id: \.offset
            ) {
              Text($0.element).foregroundStyle(.orange)
            }
            ForEach(Array(selected.changes.enumerated()), id: \.offset) { Text($0.element) }
            Button("Apply reviewed changes") { confirm = true }.buttonStyle(.borderedProminent)
          }
        }
        if let preview, !preview.history.isEmpty {
          Section("Revision history") {
            Text("Restore the whole shared folder as a new version. Sync local edits first.").font(
              .caption)
            ForEach(preview.history.reversed()) { version in
              Button(
                "Review restore · " + version.date.formatted(date: .abbreviated, time: .standard)
              ) {
                reviewRestore(version.id)
              }.disabled(!preview.plan.changes.isEmpty)
            }
          }
        }
      }
      .formStyle(.grouped)
      .navigationTitle("Private sync")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") { library.action = nil }.disabled(library.busy)
        }
      }
      .disabled(library.busy)
      .confirmationDialog(
        "Apply these changes to the shared folder and this device?", isPresented: $confirm,
        titleVisibility: .visible
      ) {
        Button("Apply changes") { apply() }
      }
      .confirmationDialog(
        "Remove credentials from this device? Local files and encrypted history will stay here.",
        isPresented: $disconnect, titleVisibility: .visible
      ) {
        Button("Disconnect", role: .destructive) {
          do {
            try SavedPair.remove(root)
            library.action = nil
          } catch { self.error = error.localizedDescription }
        }
      }
    }
    .interactiveDismissDisabled(library.busy)
    .frame(minWidth: 310, minHeight: 420)
    .task {
      do {
        saved = try SavedPair.read(root)
        scope = saved?.folder ?? ""
        ready = true
      } catch { self.error = error.localizedDescription }
    }
  }

  private func perform(_ progress: String, action: @escaping @MainActor () async throws -> Void) {
    guard !library.locked else { return }
    error = nil
    message = progress
    library.busy = true
    Task { @MainActor in
      defer { library.busy = false }
      do { try await action() } catch {
        canReset = await engine?.hasPendingWork ?? false
        message = "Needs attention · local changes retained"
        self.error = error.localizedDescription
        selected = nil
        preview = nil
      }
    }
  }

  private func inspect() {
    guard let configuration else { return }
    perform("Checking encrypted history…") {
      guard library.index.drafts.isEmpty else {
        throw VaultIssue("Save or discard recovered drafts first.")
      }
      let client = try VaultSync(root: root, scope: scope, pair: configuration)
      engine = client
      let report = try await client.preview(deleteMissing: deletes)
      if saved == nil {
        let device = SavedPair(pair: configuration, folder: scope)
        try device.save(root)
        saved = device
        code = ""
      }
      preview = report
      canReset = await client.hasPendingWork
      selected = report.plan
      message = "\(report.plan.changes.count) changes · \(report.queued) queued transfers"
    }
  }

  private func reviewRestore(_ id: UUID) {
    guard let engine else { return }
    perform("Reading revision…") {
      selected = try await engine.restore(id)
      message = "Review restore · " + String(id.uuidString.prefix(8))
    }
  }

  private func apply() {
    guard let engine, let selected else { return }
    perform("Syncing…") {
      try await engine.apply(selected)
      library.busy = false
      library.action = nil
      library.syncMessage = "Sync completed · " + Date().formatted(date: .omitted, time: .shortened)
      library.open(root, select: library.selection)
    }
  }
}
