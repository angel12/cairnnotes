import CryptoKit
import Security
import SwiftUI

struct SavedPair: Codable, Equatable, Sendable {
  let pair: SyncPair
  let folder: String
  var live: Bool?
  var coedit: Bool?
  var inkPreview: Bool?
  var folderIdentity: String?
  var pendingToken: String?

  static func decode(_ data: Data) throws -> [SavedPair] {
    let decoder = JSONDecoder()
    if let entries = try? decoder.decode([Self].self, from: data) { return entries }
    return [try decoder.decode(Self.self, from: data)]
  }

  static func validate(_ root: URL, entries: [Self]) throws {
    var paths = Set<String>()
    var shares = Set<String>()
    for entry in entries {
      try entry.pair.validate()
      let scope = entry.folder.isEmpty ? "" : linkKey(path: entry.folder)
      if !scope.isEmpty { _ = try VaultDisk(root: root).file(entry.folder) }
      guard entry.pair.folderOnly != true || !scope.isEmpty,
        shares.insert(entry.pair.share).inserted,
        !paths.contains(where: {
          scope.isEmpty || $0.isEmpty || $0 == scope || $0.hasPrefix(scope + "/")
            || scope.hasPrefix($0 + "/")
        })
      else { throw VaultIssue("Use a separate, non-overlapping folder for each share.") }
      paths.insert(scope)
    }
  }

  func checkFolder(_ root: URL) throws {
    if let folderIdentity, try SyncIdentity.account(root.appending(path: folder)) != folderIdentity
    {
      throw VaultIssue("Shared folder identity changed. Verify the files before pairing again.")
    }
  }

  private static func query(account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "com.cairnnotes.private-sync.v1",
      kSecAttrAccount as String: account,
    ]
  }

  @MainActor static func read(_ root: URL) throws -> [SavedPair] {
    let entries = try saved(account: SyncIdentity.account(root))
    try updateScopes(root, entries)
    return entries
  }

  static func saved(account: String) throws -> [SavedPair] {
    var attributes = query(account: account)
    attributes[kSecReturnData as String] = true
    var value: CFTypeRef?
    let status = SecItemCopyMatching(attributes as CFDictionary, &value)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess, let data = value as? Data else {
      throw VaultIssue("Cannot read this device’s Keychain.")
    }
    return try decode(data)
  }

  private static var scopesURL: URL {
    URL.applicationSupportDirectory.appending(path: "SyncScopes.json")
  }

  private static func readScopes() throws -> [String: String] {
    FileManager.default.fileExists(atPath: scopesURL.path)
      ? try JSONDecoder().decode([String: String].self, from: Data(contentsOf: scopesURL)) : [:]
  }

  private static func writeScopes(_ scopes: [String: String]) throws {
    try FileManager.default.createDirectory(
      at: scopesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    // Folder paths and share IDs; protected at rest but kept in backups so a
    // restored device still refuses overlapping connections.
    try VaultDisk.writePrivately(JSONEncoder().encode(scopes), to: scopesURL)
  }

  private static func scopePath(_ root: URL, _ folder: String) -> String {
    linkKey(path: root.appending(path: folder).resolvingSymlinksInPath().standardizedFileURL.path)
  }

  static func updateScopes(_ root: URL, _ entries: [Self], commit: Bool = true) throws {
    let prior = try readScopes()
    let account = try SyncIdentity.account(root)
    var scopes = prior.filter { $0.key != account && !$0.key.hasPrefix(account + "/") }
    for entry in entries {
      let path = scopePath(root, entry.folder)
      guard
        !scopes.values.contains(where: {
          path == $0 || path.hasPrefix($0 + "/") || $0.hasPrefix(path + "/")
        })
      else {
        throw VaultIssue("This folder overlaps another connected vault. Disconnect it first.")
      }
      scopes[account + "/" + entry.pair.share] = path
    }
    if !commit || prior == scopes { return }
    try writeScopes(scopes)
  }

  /// A connection registered for another vault identity whose folder overlaps this
  /// vault, while no directory with that identity remains on the recorded path.
  /// A vault restored from backup, migrated or copied back to the same path gets a
  /// new identity; its old registration would otherwise refuse every new pairing.
  struct StaleScope: Equatable, Sendable {
    /// The previous vault's identity, which is also its Keychain account.
    let account: String
    let share: String
    let path: String
  }

  /// Never lists an entry whose vault may still be on the recorded path, and never
  /// changes anything: removing or adopting one is the user's decision, because the
  /// identity check is what stops a different folder inheriting a connection.
  static func staleScopes(_ root: URL) throws -> [StaleScope] {
    let account = try SyncIdentity.account(root)
    let real = root.resolvingSymlinksInPath().standardizedFileURL
    let rootKey = scopePath(root, "")
    var result: [StaleScope] = []
    for (key, path) in try readScopes() {
      let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
      guard parts.count == 2, parts[0] != account,
        path == rootKey || path.hasPrefix(rootKey + "/") || rootKey.hasPrefix(path + "/"),
        present(parts[0], along: path, root: real, rootKey: rootKey) == false
      else { continue }
      result.append(StaleScope(account: parts[0], share: parts[1], path: path))
    }
    return result.sorted { ($0.account, $0.share) < ($1.account, $1.share) }
  }

  /// Whether a directory with identity `account` lies on the way to `path`: this
  /// vault, its ancestors, or the folders between it and `path`. Nil when a
  /// case-folded folder name matches more than one directory.
  private static func present(_ account: String, along path: String, root: URL, rootKey: String)
    -> Bool?
  {
    let components = root.pathComponents
    var candidates = components.indices.map {
      URL(fileURLWithPath: NSString.path(withComponents: Array(components[...$0])))
    }
    if path.hasPrefix(rootKey + "/") {
      var current = root
      for name in path.dropFirst(rootKey.count + 1).split(separator: "/").map(String.init) {
        // An unreadable folder may still hold the vault, so it is not known to be gone.
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: current.path)
        else { return nil }
        let matches = entries.filter { linkKey(path: $0) == name }
        if matches.isEmpty { break }
        guard matches.count == 1 else { return nil }
        current = current.appending(path: matches[0])
        candidates.append(current)
      }
    }
    return candidates.contains { (try? SyncIdentity.account($0)) == account }
  }

  /// Every registration of `account` must be stale, so a vault that is still
  /// present keeps all of its connections.
  private static func staleRegistrations(_ root: URL, account: String) throws -> [String: String] {
    let stale = try staleScopes(root).filter { $0.account == account }
    let all = try readScopes().filter { $0.key.hasPrefix(account + "/") }
    guard !stale.isEmpty, all.count == stale.count else {
      throw VaultIssue("That connection belongs to a vault that is still here. Reopen sync.")
    }
    return all
  }

  /// Removes a previous copy's registration and its saved credentials. Local files
  /// and encrypted history stay. If that copy was moved rather than replaced, it
  /// must be paired again where it is now.
  @MainActor static func forget(_ root: URL, account: String) throws {
    let registered = try staleRegistrations(root, account: account)
    let status = SecItemDelete(query(account: account) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw VaultIssue("Cannot update Keychain (\(status)).")
    }
    try writeScopes(try readScopes().filter { registered[$0.key] == nil })
    generation = UUID()
  }

  /// Moves a previous copy's saved connections to this vault after the user confirms
  /// that this folder is that copy. Its sync state does not move: the first sync
  /// starts without a baseline and needs review, so restored older files are
  /// merged as a new device, keeping both versions, never published as edits.
  @MainActor static func adopt(_ root: URL, account: String) throws -> [SavedPair] {
    let registered = try staleRegistrations(root, account: account)
    let current = try read(root)
    let previous = try saved(account: account)
    guard !previous.isEmpty else {
      throw VaultIssue("No saved credentials for that connection. Forget it and pair again.")
    }
    let adopted = previous.map { entry in
      var copy = entry
      copy.folderIdentity =
        entry.folder.isEmpty ? nil : try? SyncIdentity.account(root.appending(path: entry.folder))
      return copy
    }
    try writeScopes(try readScopes().filter { registered[$0.key] == nil })
    do {
      try store(root, replacing: current, with: current + adopted)
    } catch {
      try? writeScopes(try readScopes().merging(registered) { kept, _ in kept })
      throw error
    }
    // The credentials now live under this vault. An undeletable old item is inert.
    _ = SecItemDelete(query(account: account) as CFDictionary)
    return current + adopted
  }

  @MainActor static func preflight(_ root: URL, entries: [Self]) throws {
    try validate(root, entries: entries)
    try updateScopes(root, entries, commit: false)
  }

  // All windows share the main actor. No suspension between the prior-state
  // check, scope registration and Keychain update, including rollback.
  @MainActor private(set) static var generation = UUID()
  @MainActor static func store(_ root: URL, replacing prior: [Self], with entries: [Self]) throws {
    guard try read(root) == prior else {
      throw VaultIssue("Connections changed in another window. Reopen sync.")
    }
    try validate(root, entries: entries)
    try updateScopes(root, entries)
    var attributes = query(account: try SyncIdentity.account(root))
    let status: OSStatus
    if entries.isEmpty {
      status = SecItemDelete(attributes as CFDictionary)
    } else {
      let data = try JSONEncoder().encode(entries)
      if prior.isEmpty {
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        status = SecItemAdd(attributes as CFDictionary, nil)
      } else {
        status = SecItemUpdate(
          attributes as CFDictionary, [kSecValueData as String: data] as CFDictionary)
      }
    }
    guard status == errSecSuccess else {
      try? updateScopes(root, prior)
      throw VaultIssue("Cannot update Keychain (\(status)).")
    }
    #if os(iOS)
      // The Keychain remains authoritative if a file provider cannot create a bookmark.
      try? BackgroundSync.register(root, entries: entries)
    #endif
    generation = UUID()
  }
}

struct SyncSettings: View {
  @ObservedObject var library: Library
  let root: URL
  @State private var code = ""
  @State private var scope = ""
  @State private var saved: SavedPair?
  @State private var connections: [SavedPair] = []
  @AppStorage("collaborationName") private var collaborationName = ""
  @AppStorage("syncInterval") private var syncInterval = 5
  @AppStorage("backgroundSync") private var backgroundSync = false
  @State private var enableLive = false
  @State private var enableInk = false
  @State private var engine: VaultSync?
  @State private var preview: SyncPreview?
  @State private var selected: SyncPlan?
  @State private var localChoices = Set<String>()
  @State private var deletes = false
  @State private var message = "Sync paused · preview to connect"
  @State private var error: String?
  @State private var confirm = false
  @State private var confirmCheckpoint = false
  @State private var historyOpen = false
  @State private var canReset = false
  @State private var reset = false
  @State private var disconnect = false
  @State private var ready = false
  @State private var stale: [SavedPair.StaleScope] = []
  @State private var adopting: String?
  @State private var forgetting: String?

  private var configuration: SyncPair? { saved?.pair ?? (try? SyncPair(code: code)) }
  var body: some View {
    NavigationStack {
      ScrollViewReader { proxy in
        Form {
          Section("Status") {
            if let live = library.syncMessage, live != message {
              Text(live).textSelection(.enabled)
            }
            if deletes {
              Label(
                "Missing local files will be proposed for deletion.",
                systemImage: "exclamationmark.triangle")
            }
            Button(saved == nil ? "Pair and preview" : "Preview changes") { inspect() }
              .disabled(
                configuration == nil || !ready
                  || (configuration?.folderOnly == true && scope.isEmpty)
              )
            if library.busy { ProgressView(message) } else { Text(message).textSelection(.enabled) }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if selected != nil {
              Button("Review changes") { proxy.scrollTo("syncReview", anchor: .top) }
            }
          }.id("syncStatus")
          if !stale.isEmpty {
            Section("Previous connection") {
              Text(
                "This folder was connected under a different identity, usually because it was restored from a backup, migrated or copied back. Its old connection blocks pairing here."
              )
              .font(.caption)
              ForEach(Array(Set(stale.map(\.account))).sorted(), id: \.self) { account in
                let shares = stale.filter { $0.account == account }.map {
                  String($0.share.prefix(8))
                }
                LabeledContent("Share", value: shares.joined(separator: ", "))
                HStack {
                  Button("Use with this folder…") { adopting = account }
                  Spacer()
                  Button("Forget…", role: .destructive) { forgetting = account }
                }.buttonStyle(.borderless)
              }
            }
            .confirmationDialog(
              "Is this folder the same vault, restored or copied back?",
              isPresented: Binding(get: { adopting != nil }, set: { if !$0 { adopting = nil } }),
              titleVisibility: .visible, presenting: adopting
            ) { account in
              Button("Use connection with this folder") { resolveStale(account, adopt: true) }
            } message: { _ in
              Text(
                "Its credentials move to this folder. If the vault was moved elsewhere instead, open it there. The first sync needs review and keeps both versions of any file that differs."
              )
            }
            .confirmationDialog(
              "Forget the previous connection?",
              isPresented: Binding(
                get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }),
              titleVisibility: .visible, presenting: forgetting
            ) { account in
              Button("Forget connection", role: .destructive) {
                resolveStale(account, adopt: false)
              }
            } message: { _ in
              Text(
                "Removes its saved credentials from this device. Files and encrypted history stay. If the vault was moved elsewhere, pair it again there."
              )
            }
          }
          if !connections.isEmpty {
            Section("Connections") {
              Picker(
                "Folder",
                selection: Binding(
                  get: { saved?.pair.share ?? "" },
                  set: { id in
                    select(connections.first { $0.pair.share == id })
                  })
              ) {
                ForEach(connections, id: \.pair.share) { connection in
                  Text(connection.folder.isEmpty ? "Entire vault" : connection.folder).tag(
                    connection.pair.share)
                }
                Text("Add connection…").tag("")
              }
            }
          }
          Section("Account") {
            NavigationLink("Cairn account") {
              AccountView(
                server: saved?.pair.server ?? configuration?.server, connections: connections)
            }
          }
          Section("Connection") {
            if saved == nil {
              SecureField("Paste pairing or invitation code", text: $code)
                .autocorrectionDisabled()
              PairingQRImport(code: $code)
              if configuration != nil {
                DisclosureGroup("Show pairing QR code") {
                  Text("Anyone who scans this code can use its credentials.").font(.caption)
                  PairingQR(code: code)
                }
              }
              Picker("Share", selection: $scope) {
                Text(configuration?.folderOnly == true ? "Choose a folder" : "Entire vault").tag("")
                ForEach(library.index.folders.sorted(), id: \.self) { Text($0).tag($0) }
              }
              Text(
                "Use one sync service per folder. Keep the recovery key offline. A pairing code grants access to the share."
              )
              .font(.caption)
            } else {
              LabeledContent("Folder", value: scope.isEmpty ? "Entire vault" : scope)
              if saved?.pendingToken != nil {
                Text("Invitation pending. Choose Preview changes to finish connecting.")
              } else if let saved {
                if saved.pair.owner == true {
                  NavigationLink("Members and invitations") { MembersView(pair: saved.pair) }
                }
                if saved.folder.isEmpty && saved.pair.folderOnly != true
                  && UserDefaults.standard.string(forKey: saved.pair.roleKey) != "viewer"
                {
                  NavigationLink("Pair another device") { PrivateDevicePairing(pair: saved.pair) }
                }
                Toggle(
                  "Automatic sync",
                  isOn: Binding(
                    get: { saved.live == true },
                    set: { on in
                      if on { enableLive = true } else { setLive(false) }
                    })
                ).confirmationDialog(
                  "Automatically exchange saved files in this connection?",
                  isPresented: $enableLive, titleVisibility: .visible
                ) {
                  Button("Enable automatic sync") { setLive(true) }
                } message: {
                  Text(
                    "Includes attachments, moves and notes you send to Trash in Cairn. First sync, conflicts, unexpected missing files and large removals require review."
                  )
                }
                if saved.live == true {
                  Toggle(
                    "Coedit open notes",
                    isOn: Binding(
                      get: { saved.coedit == true },
                      set: { setLive(true, coedit: $0) }))
                  if saved.pair.folderOnly != true {
                    Toggle(
                      "Live drawing previews",
                      isOn: Binding(
                        get: { saved.inkPreview == true },
                        set: { if $0 { enableInk = true } else { setLive(true, ink: false) } }
                      )
                    ).confirmationDialog(
                      "Share unsaved drawing strokes?", isPresented: $enableInk,
                      titleVisibility: .visible
                    ) {
                      Button("Enable live drawing previews") { setLive(true, ink: true) }
                    } message: {
                      Text(
                        "Authorized devices can see strokes you later undo or discard. The server sees timing and sizes. Enable this on each device to view previews. Viewers can only receive."
                      )
                    }
                  }
                  if saved.coedit == true || saved.pair.folderOnly != true {
                    TextField("Your cursor name", text: $collaborationName)
                  }
                  Text(
                    "Editors share unsaved text and cursor positions with other connected devices while a note is open. Viewers only receive changes."
                  )
                  .font(.caption)
                }
              }
              Button("Disconnect device", role: .destructive) { disconnect = true }
            }
            if let configuration {
              if configuration.folderOnly == true {
                Label("Shared folder", systemImage: "person.2")
                Text(
                  "Choose a dedicated folder. Editors can publish all visible files in it. Members can read its full history."
                ).font(.caption)
              }
              if let access = preview?.access {
                LabeledContent("Access at preview", value: access == .viewer ? "Viewer" : "Editor")
              }
              LabeledContent("Server", value: configuration.server.absoluteString)
              LabeledContent("Share ID", value: configuration.share).font(.caption)
            }
          }
          if saved?.live == true {
            NavigationLink("Automatic sync schedule") { schedule }
          }
          Section {
            if preview?.access == .viewer {
              Text("Viewers can download changes. Local edits stay on this device.").font(.caption)
            } else {
              Toggle(
                "Publish locally missing files as deletions",
                isOn: Binding(
                  get: { deletes },
                  set: { value in
                    deletes = value
                    preview = nil
                    selected = nil
                  }))
            }
          } header: {
            Text("Manual sync")
          } footer: {
            if preview?.access != .viewer {
              Text(
                deletes
                  ? "Review every deletion. Unavailable files can look deleted."
                  : "Missing local files will be downloaded again."
              )
              .font(.caption)
            }
          }
          if canReset {
            Section {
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
            Text("Review changes").font(.headline).id("syncReview")
            if let plan = preview?.plan, let conflicts = plan.conflicts,
              selected.target == plan.target, preview?.access != .viewer
            {
              Section("Resolve conflicts") {
                ForEach(conflicts.keys.sorted(), id: \.self) { path in
                  if let copy = conflicts[path] {
                    DisclosureGroup(path) {
                      Text("The other version will be kept as " + copy).font(.caption)
                      ForEach([false, true], id: \.self) { local in
                        let bytes = local ? plan.local[path] : plan.output[path]
                        Button {
                          if local { localChoices.insert(path) } else { localChoices.remove(path) }
                          self.selected = plan.choosingLocal(localChoices)
                        } label: {
                          Label(
                            local ? "Use local at original path" : "Use server at original path",
                            systemImage: localChoices.contains(path) == local
                              ? "checkmark.circle.fill" : "circle")
                        }
                        if let bytes {
                          if path.lowercased().hasSuffix(".md") {
                            Text(String(decoding: bytes.prefix(2048), as: UTF8.self))
                              .font(.caption.monospaced()).textSelection(.enabled)
                          }
                          Text("\(bytes.count) bytes").font(.caption).foregroundStyle(.secondary)
                        }
                      }
                    }
                  }
                }
              }
            }
            Section("Pending changes") {
              ForEach(Array(reviewNotes(selected).enumerated()), id: \.offset) {
                Text($0.element).foregroundStyle(.orange)
              }
              ForEach(Array(selected.changes.enumerated()), id: \.offset) { Text($0.element) }
              if preview?.canApply == false {
                Text(
                  preview?.history.isEmpty == true
                    ? "Waiting for an editor to publish the first snapshot."
                    : "This preview would upload local changes. Back up those edits outside the folder and restore the last synced files, or ask for editor access."
                ).foregroundStyle(.orange)
              } else {
                Button("Apply reviewed changes") { confirm = true }.buttonStyle(.borderedProminent)
                  .tint(Color(EditorColor.cairnFill)).foregroundStyle(.white)
              }
            }
          }
          if let preview, preview.access != .viewer, !preview.history.isEmpty {
            Button("Revision history") { historyOpen = true }
          }
        }
        .formStyle(.grouped)
        .onChange(of: error) { _, value in
          if value != nil { proxy.scrollTo("syncStatus", anchor: .top) }
        }
        .onChange(of: library.busy) { _, busy in
          if !busy { proxy.scrollTo("syncStatus", anchor: .top) }
        }
      }
      .navigationDestination(isPresented: $historyOpen) {
        if let preview, preview.access != .viewer {
          Form {
            Section("Revision history") {
              if preview.plan.changes.isEmpty, !preview.needsBaseline, let engine, let saved,
                saved.pair.folderOnly != true || saved.pair.owner == true
              {
                Button("Create retention checkpoint…") { confirmCheckpoint = true }
                  .confirmationDialog(
                    "Have all writers upgraded?", isPresented: $confirmCheckpoint,
                    titleVisibility: .visible
                  ) {
                    Button("Create checkpoint and require updated clients") {
                      historyOpen = false
                      perform("Re-encrypting a complete snapshot…") {
                        guard try SavedPair.read(root).contains(saved) else {
                          throw SyncFault.historyChanged
                        }
                        let ids = try await engine.checkpoint()
                        self.preview = nil
                        selected = nil
                        message =
                          "Checkpoint created. Share, base and snapshot IDs for the administrator\n"
                          + saved.pair.share + " " + ids.base + " " + ids.snapshot
                      }
                    }
                  }
                Text(
                  "Uploads every file again and blocks older writers. Upgrade all devices first. An administrator must approve pruning separately."
                )
                .font(.caption)
              }
              Text("Restore the whole shared folder as a new version. Sync local edits first.")
                .font(
                  .caption)
              ForEach(preview.history.reversed()) { version in
                Button(
                  "Review restore · " + version.date.formatted(date: .abbreviated, time: .standard)
                ) {
                  historyOpen = false
                  reviewRestore(version.id)
                }.disabled(!preview.plan.changes.isEmpty)
              }
            }
          }.formStyle(.grouped).navigationTitle("Revision history")
        }
      }
      .navigationTitle("Private sync")
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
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
            guard let saved else { return }
            try SavedPair.store(
              root, replacing: connections, with: connections.filter { $0 != saved })
            library.automaticSyncResults[saved.folder] = nil
            library.syncNeedsAttention = false
            library.syncMessage = nil
            library.action = nil
          } catch { self.error = error.localizedDescription }
        }
      }
    }
    .interactiveDismissDisabled(library.busy)
    .frame(minWidth: 310, minHeight: 420)
    .task {
      do {
        connections = try SavedPair.read(root)
        stale = (try? SavedPair.staleScopes(root)) ?? []
        select(connections.first)
        ready = true
        #if os(iOS)
          if connections.contains(where: { $0.live == true }) {
            try BackgroundSync.register(root, entries: connections)
          }
        #endif
      } catch { self.error = error.localizedDescription }
    }
  }

  private var schedule: some View {
    Form {
      Section {
        Picker("Check for changes", selection: $syncInterval) {
          ForEach([5, 15, 30, 60, 300], id: \.self) { seconds in
            Text(seconds < 60 ? "\(seconds) seconds" : "\(seconds / 60) min").tag(seconds)
          }
        }
        Toggle("Background sync", isOn: $backgroundSync)
        #if os(iOS)
          Button("Refresh background access") {
            error = nil
            do {
              try BackgroundSync.register(root, entries: connections)
              BackgroundSync.schedule()
              message = BackgroundSync.warning ?? "Background access updated"
            } catch { self.error = error.localizedDescription }
            scheduleResult = self.error ?? message
          }
          if let warning = BackgroundSync.warning { Text(warning).foregroundStyle(.orange) }
        #endif
        if let scheduleResult { Text(scheduleResult) }
        if let message = library.syncMessage { Text(message).textSelection(.enabled) }
      } header: {
        Text("All automatic connections")
      } footer: {
        #if os(iOS)
          Text(
            "iOS decides when to refresh paired vaults in the background. The interval applies while active."
          )

        #else
          Text("Continue checking open vaults while Cairn is in the background.").font(.caption)
        #endif

      }
    }.formStyle(.grouped).navigationTitle("Sync schedule")
  }
  @State private var scheduleResult: String?

  private func reviewNotes(_ plan: SyncPlan) -> [String] {
    var notes = plan.warnings + (preview?.notices ?? [])
    if let skipped = preview?.skippedNotice { notes.append(skipped) }
    return notes
  }

  private func resolveStale(_ account: String, adopt: Bool) {
    do {
      if adopt {
        connections = try SavedPair.adopt(root, account: account)
        select(connections.first)
        message = "Connection restored · preview to review the first sync"
      } else {
        try SavedPair.forget(root, account: account)
        message = "Previous connection removed"
      }
      library.syncGeneration = UUID()
    } catch { self.error = error.localizedDescription }
    stale = (try? SavedPair.staleScopes(root)) ?? []
  }

  private func select(_ entry: SavedPair?) {
    saved = entry
    scope = entry?.folder ?? ""
    code = ""
    preview = nil
    selected = nil
    engine = nil
    canReset = false
    deletes = false
    error = nil
    message = "Preview to check access and changes"
  }

  private func setLive(_ on: Bool, coedit: Bool? = nil, ink: Bool? = nil) {
    guard var entry = saved, let i = connections.firstIndex(of: entry) else { return }
    do {
      try entry.checkFolder(root)
      if on && !entry.folder.isEmpty && entry.folderIdentity == nil {
        entry.folderIdentity = try SyncIdentity.account(root.appending(path: entry.folder))
      }
      entry.live = on
      entry.coedit = on && (coedit ?? entry.coedit ?? false)
      entry.inkPreview = on && (ink ?? entry.inkPreview ?? false)
      library.liveRevision = UUID()
      var updated = connections
      updated[i] = entry
      try SavedPair.store(root, replacing: connections, with: updated)
      connections = updated
      saved = entry
      library.syncGeneration = UUID()
      library.syncNeedsAttention = false
      library.automaticSyncResults[entry.folder] = on ? "Awaiting sync" : nil
      library.syncMessage = on ? "Live sync enabled" : "Live sync paused"
    } catch { self.error = error.localizedDescription }
  }

  private func perform(_ progress: String, action: @escaping @MainActor () async throws -> Void) {
    guard !library.locked, !library.dirty else { return }
    let claiming = configuration?.invitation == true
    error = nil
    message = progress
    library.busy = true
    Task { @MainActor in
      defer { library.busy = false }
      do { try await action() } catch {
        canReset = await engine?.hasPendingWork ?? false
        if saved?.pendingToken != nil {
          message = "Invitation pending. Retry Preview changes on this connection."
        } else if claiming && saved != nil {
          message = "Invitation claimed and saved. Retry Preview changes to finish connecting."
        } else if canReset {
          message =
            "Sync interrupted. Local changes retained. Preview again to review pending work."
        } else {
          message = "Needs attention · local changes retained"
        }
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
        throw VaultIssue("Save or discard drafts first.")
      }
      var device = saved ?? SavedPair(pair: configuration, folder: scope)
      if saved == nil {
        try SavedPair.preflight(root, entries: connections + [device])
        let folder = try SyncFolder(root: root, folder: scope)
        if !scope.isEmpty {
          device.folderIdentity = try SyncIdentity.account(folder.disk.root)
        }
        if configuration.invitation == true {
          // Reading every file stays off the main actor (#121). Scan first so no
          // suspension separates the connections check from `remember`.
          let empty = try await Task.detached(priority: .userInitiated) {
            let contents = try folder.inventory()
            return contents.files.isEmpty && contents.skipped.isEmpty
          }.value
          guard empty else {
            throw VaultIssue("Choose an empty folder to join this share.")
          }
          guard try SavedPair.read(root) == connections else {
            throw VaultIssue("Connections changed. Reopen sync.")
          }
          device.pendingToken = SyncPair.randomToken()
          try remember(device)
        }
      }
      try device.checkFolder(root)
      if let token = device.pendingToken {
        let claimed: SyncPair
        do { claimed = try await configuration.claim(device: token) } catch SyncFault.http(403) {
          throw VaultIssue(
            "Invitation used, expired or revoked. Disconnect and ask the owner for a new code.")
        }
        let prior = try SavedPair.read(root)
        guard let i = prior.firstIndex(of: device) else {
          throw VaultIssue("Connection changed. Reopen sync.")
        }
        device = SavedPair(pair: claimed, folder: scope, folderIdentity: device.folderIdentity)
        var updated = prior
        updated[i] = device
        try SavedPair.store(root, replacing: prior, with: updated)
        connections = updated
        saved = device
        try device.checkFolder(root)
      }
      let client = try await VaultSync.connect(
        root: root, scope: scope, pair: device.pair, expectedIdentity: device.folderIdentity)
      engine = client
      let report = try await client.preview(deleteMissing: deletes, coedit: device.coedit == true)
      if report.access == .viewer { deletes = false }
      if saved == nil { try remember(device) }
      // Lets a signed-in account revoke this credential if the device is lost.
      let paired = device.pair
      Task { await AccountClient.shared.linkIfSignedIn(paired) }
      localChoices = []
      preview = report
      canReset = await client.hasPendingWork
      selected = report.plan
      message = "\(report.plan.changes.count) changes · \(report.queued) queued transfers"
    }
  }

  private func remember(_ device: SavedPair) throws {
    try SavedPair.store(root, replacing: connections, with: connections + [device])
    connections.append(device)
    saved = device
    code = ""
  }

  private func reviewRestore(_ id: UUID) {
    guard let engine else { return }
    perform("Reading revision…") {
      selected = try await engine.restore(id)
      message = "Review restore · " + String(id.uuidString.prefix(8))
    }
  }

  private func apply() {
    guard let engine, let preview, let selected else { return }
    perform("Syncing…") {
      guard let saved, try SavedPair.read(root).contains(saved) else {
        throw VaultIssue("Connection changed. Reopen sync.")
      }
      try saved.checkFolder(root)
      let account = try SyncIdentity.account(root)
      guard Library.pollingVaults.insert(account).inserted else { throw SyncFault.busy }
      defer { Library.pollingVaults.remove(account) }
      let reservation = VaultReservation(account)
      defer { reservation.release() }
      let result = try await engine.apply(
        selected, reservation: reservation,
        beforeFinish: {
          Library.saveSyncedPaths(root, folder: saved.folder, preview: preview, applied: selected)
        })
      if result == .noLocalWrites && !preview.moves.isEmpty { await reservation.acquire() }
      library.didInstallSync(root, folder: saved.folder, preview: preview, applied: selected)
      library.busy = false
      library.action = nil
      library.syncNeedsAttention = false
      let message = "Sync completed · " + Date().formatted(date: .omitted, time: .shortened)
      if saved.live == true { library.automaticSyncResults[saved.folder] = message }
      library.syncMessage = message
      library.open(root, select: library.selection)
    }
  }
}

private struct PrivateDevicePairing: View {
  let pair: SyncPair
  @State private var code: String?
  @State private var busy = false
  @State private var error: String?

  var body: some View {
    Form {
      Text("This code gives another device read and write access to your entire synced vault.")
      if let code {
        Text("Save or scan this code before leaving. You can revoke this device from the admin dashboard.")
        PairingQR(code: code)
        ShareLink("Share pairing code", item: code)
        Button("Hide code") { self.code = nil }
      } else {
        Button("Generate pairing code") {
          busy = true
          error = nil
          Task {
            defer { busy = false }
            do { code = try await pair.pairPrivateDevice() }
            catch SyncFault.http(403) {
              error = "Use a device with an administrator-issued private editor code."
            } catch SyncFault.http(404), SyncFault.http(405) {
              error = "Update the sync server to generate pairing codes from Cairn."
            } catch { self.error = error.localizedDescription }
          }
        }.disabled(busy)
        if busy { ProgressView() }
      }
      if let error { Text(error).foregroundStyle(.red) }
    }
    .navigationTitle("Pair another device")
  }
}
