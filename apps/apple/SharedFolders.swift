import SwiftUI

struct MembersView: View {
  let pair: SyncPair
  @State private var report: Membership?
  @State private var label = ""
  @State private var role = "viewer"
  @State private var code = ""
  @State private var error: String?
  @State private var removing: ShareMember?
  @State private var busy = false

  private func perform(_ action: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true
    error = nil
    Task { @MainActor in
      defer { busy = false }
      do {
        try await action()
        report = try await pair.membership()
      } catch SyncFault.http(412) {
        do {
          report = try await pair.membership()
          error = "Membership changed. Review the updated list and try again."
        } catch { self.error = error.localizedDescription }
      } catch {
        self.error = error.localizedDescription
      }
    }
  }

  var body: some View {
    Form {
      Section("Folder access") {
        if let report {
          LabeledContent("Key generation", value: String(report.epoch + 1))
        }
        if busy { ProgressView() }
        if let error { Text(error).foregroundStyle(.red) }
        Button("Refresh members") { perform {} }
      }
      if !code.isEmpty {
        Section("One-time invitation") {
          Text(
            "Send this private code to the intended device. It expires in 24 hours and cannot be shown again after leaving this screen."
          )
          PairingQR(code: code)
          ShareLink(item: code) { Label("Share invitation", systemImage: "square.and.arrow.up") }
          Button("Hide code") { code = "" }
        }
      }
      if let report {
        Section("Invite a device") {
          TextField("Device label", text: $label)
          Text("The server can see this label. Members can read the full history of this folder.")
            .font(.caption)
          Picker("Access", selection: $role) {
            Text("Viewer").tag("viewer")
            Text("Editor").tag("editor")
          }.pickerStyle(.segmented)
          Button("Create invitation") {
            perform {
              code = try await pair.invite(report, label: label, role: role)
              label = ""
            }
          }.disabled(
            !code.isEmpty || !ShareMember.acceptsInvitationLabel(label))
        }
        Section("Members and invitations") {
          if report.members.isEmpty { Text("Only this owner has access.") }
          ForEach(report.members) { member in
            VStack(alignment: .leading, spacing: 6) {
              Text(verbatim: member.displayLabel).font(.headline)
              Text(member.role.capitalized + " · " + String(member.id.prefix(8))).foregroundStyle(
                .secondary)
              if member.pending {
                Text(
                  "Invitation expires "
                    + Date(timeIntervalSince1970: Double(member.expires)).formatted()
                ).font(.caption)
              }
              HStack {
                let next = member.role == "editor" ? "viewer" : "editor"
                Button("Make " + next) {
                  perform { try await pair.changeRole(report, id: member.id, role: next) }
                }
                Spacer()
                Button("Revoke", role: .destructive) { removing = member }
              }.buttonStyle(.borderless)
            }
          }
        }
      }
    }.formStyle(.grouped).navigationTitle("Members")
      .disabled(busy).interactiveDismissDisabled(busy)
      .task { perform {} }
      .confirmationDialog(
        "Revoke access and rotate the folder key?",
        isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
        titleVisibility: .visible, presenting: removing
      ) { member in
        Button(role: .destructive) {
          guard let report else { return }
          perform {
            try await pair.revoke(report, id: member.id)
            code = ""
          }
        } label: {
          Text(verbatim: "Revoke " + member.displayLabel)
        }
      } message: { member in
        Text(
          verbatim: "Device " + member.id.prefix(8)
            + ". Other members keep access. Existing copies cannot be taken back.")
      }
  }
}

/// What one automatic install does to a note that is open in a pane.
@MainActor private final class InstallingNote {
  let path: String
  let name: String
  let note: OpenNote
  let previous: (path: String, before: Data, after: Data)?
  var staged: Data?
  var destination: String?
  var holding = false
  init(
    path: String, name: String, note: OpenNote, previous: (path: String, before: Data, after: Data)?
  ) {
    self.path = path
    self.name = name
    self.note = note
    self.previous = previous
  }
}

extension Library {
  func publishSyncStatus(_ fallback: String?, paused: Bool = false) {
    var issues = automaticSyncWarnings.values.sorted()
    if paused { issues.append("Sync paused") }
    syncNeedsAttention = !issues.isEmpty
    syncMessage = issues.isEmpty ? fallback : issues.joined(separator: " · ")
  }

  func clearSyncWarning(for folder: String, fallback: String? = nil) {
    automaticSyncWarnings[folder] = nil
    publishSyncStatus(fallback)
  }

  /// Only explicit in-scope operations are eligible for automatic publication.
  /// A failed journal write falls back to manual review on the next scan.
  func syncAction(from: String, to: String? = nil) -> @Sendable () -> Void {
    guard let root, let entries = try? SavedPair.read(root) else { return {} }
    for entry in entries where entry.live == true && entry.pendingToken == nil {
      let prefix = entry.folder.isEmpty ? "" : entry.folder + "/"
      guard from.hasPrefix(prefix), to?.hasPrefix(prefix) != false,
        let directory = try? SyncFileAction.directory(root: root, scope: entry.folder, pair: entry.pair)
      else { continue }
      let state = directory.appending(path: entry.pair.share)
      return {
        try? SyncFileAction.record(in: state, from: String(from.dropFirst(prefix.count)),
          to: to.map { String($0.dropFirst(prefix.count)) })
      }
    }
    return {}
  }

  private var syncedMessage: String {
    "Synced · " + Date().formatted(date: .omitted, time: .shortened)
  }

  /// Menus can't draw a ProgressView, so the poll writes its percentage into the
  /// status text itself. Messages from elsewhere then never pick up a stale percentage.
  private static func progressMessage(_ message: String, _ progress: Double?) -> String {
    guard let progress else { return message }
    return message + " — " + progress.formatted(.percent.precision(.fractionLength(0)))
  }

  // A refresh task runs a single pass. Foreground polling also rescans disk
  // so external edits are detected without a change to the editor generation.
  func watchShares(
    _ vault: URL, interval: Duration = .seconds(5), once: Bool = false,
    allowed: @escaping @MainActor () -> Bool = { true }
  ) async {
    var engines: [String: (SavedPair, VaultSync)] = [:]
    var firstCheck = true
    poll: repeat {
      if !firstCheck {
        do { try await Task.sleep(for: interval) } catch { return }
      }
      firstCheck = false
      guard allowed(), canSync(vault) else { continue }
      // A connection change supersedes this pass, including any lookup error.
      let snapshot = SavedPair.generation
      do {
        let account = try SyncIdentity.account(vault)
        if !once && needsSyncReload(account) {
          try await refreshSyncIndex(vault, account: account)
          continue
        }
        guard Self.pollingVaults.insert(account).inserted else { continue }
        defer { Self.pollingVaults.remove(account) }
        let entries = try await SavedPair.polled(vault).filter { $0.live == true && $0.pendingToken == nil }
        guard allowed(), canSync(vault), snapshot == SavedPair.generation else { continue }
        engines = engines.filter { entries.contains($0.value.0) }
        let folders = Set(entries.map(\.folder))
        automaticSyncResults = automaticSyncResults.filter { folders.contains($0.key) }
        let hadWarnings = !automaticSyncWarnings.isEmpty
        automaticSyncWarnings = automaticSyncWarnings.filter { folders.contains($0.key) }
        guard !entries.isEmpty else {
          if hadWarnings { publishSyncStatus(nil) }
          continue
        }
        defer { if root == vault { syncProgress = nil } }
        var paused = false
        var awaitingSync = false
        for (index, entry) in entries.enumerated() {
          guard allowed(), canSync(vault), snapshot == SavedPair.generation else {
            paused = true
            break
          }
          let generation = syncGeneration
          let current = revision
          let label = entry.folder.isEmpty ? "Entire vault" : entry.folder
          syncProgress = Double(index) / Double(entries.count)
          syncMessage = Self.progressMessage("Checking " + label, syncProgress)
          do {
            try entry.checkFolder(vault)
            let client: VaultSync
            if let cached = engines[entry.pair.share] {
              client = cached.1
            } else {
              client = try await VaultSync.connect(
                root: vault, scope: entry.folder,
                pair: entry.pair, expectedIdentity: entry.folderIdentity)
              engines[entry.pair.share] = (entry, client)
            }
            let preview = try await client.preview(coedit: entry.coedit == true, automatic: true)
            let connections = try await SavedPair.polled(vault)
            guard snapshot == SavedPair.generation else { continue poll }
            guard allowed(), canSync(vault), current == revision, generation == syncGeneration,
              connections.contains(entry)
            else {
              paused = true
              break
            }
            guard preview.liveSafe else {
              let detail = preview.plan.warnings.first ?? preview.notices.first
              let message = ["Review changes", label, detail].compactMap { $0 }.joined(separator: " · ")
              automaticSyncResults[entry.folder] = message
              automaticSyncWarnings[entry.folder] = message
              continue
            }
            // Report unsyncable names without holding back everything else.
            let skipped = preview.skippedNotice
            automaticSyncWarnings[entry.folder] = skipped.map { label + " · " + $0 }
            if preview.plan.changes.isEmpty && !preview.needsBaseline {
              automaticSyncResults[entry.folder] = [syncedMessage, skipped].compactMap { $0 }
                .joined(separator: " · ")
              continue
            }
            try entry.checkFolder(vault)
            syncProgress = (Double(index) + 0.5) / Double(entries.count)
            syncMessage = Self.progressMessage(
              "Syncing " + label + " · \(preview.plan.changes.count) changes", syncProgress)
            // The focused note is compared before any other write, so a racing save can
            // defer the whole install. Another open note holds its saves meanwhile.
            let shown = Set(openPaths)
            let prefix = entry.folder.isEmpty ? "" : entry.folder + "/"
            let opened = openPaths.filter { $0.hasPrefix(prefix) }.map {
              InstallingNote(
                path: $0, name: String($0.dropFirst(prefix.count)), note: note($0),
                previous: note($0).incoming)
            }
            var installed = false
            defer {
              for item in opened {
                // A failed install may still have written the open note. Only forget
                // the update if its old bytes are on disk.
                if !installed, let staged = item.staged, root == vault,
                  let incoming = item.note.incoming, incoming.after == staged,
                  let bytes = try? VaultDisk(root: vault).file(incoming.path).read(),
                  bytes == preview.plan.local[item.name]
                {
                  item.note.incoming = item.previous
                }
                if item.holding {
                  item.note.installing = false
                  if root == vault, isOpen(item.path), item.note.dirty { autosave(item.note) }
                }
              }
            }
            let reservation = VaultReservation(account)
            defer { reservation.release() }
            let result = try await client.apply(
              preview.plan, openPath: opened.first?.name, reservation: reservation,
              beforeFinish: {
                Self.saveSyncedPaths(vault, folder: entry.folder, preview: preview, applied: preview.plan)
              }
            ) {
              guard allowed(), self.canSync(vault), Set(self.openPaths) == shown,
                self.revision == current, self.syncGeneration == generation,
                SavedPair.generation == snapshot
              else { return false }
              for (i, item) in opened.enumerated() {
                let destination = preview.moves[item.name] ?? item.name
                if destination != item.name { item.destination = prefix + destination }
                let after = preview.plan.result.first { $0.path == destination }?.bytes
                let before = preview.plan.local[item.name]
                if item.destination != nil || (i > 0 && before != after) {
                  item.holding = true
                  item.note.installing = true
                }
                if let before, let after, before != after {
                  let prior = item.note.incoming
                  let original =
                    prior?.path == item.path && prior?.after == before ? prior?.before : nil
                  item.note.incoming = (item.path, original ?? before, after)
                  item.staged = after
                }
              }
              return true
            }
            installed = true
            if result == .deferred, root == vault {
              for item in opened where item.staged != nil && item.note.incoming?.after == item.staged {
                item.note.incoming = item.previous
              }
            }
            // Finder renames may already be on disk when we publish them.
            let refresh = result == .installed || (result == .noLocalWrites && !preview.moves.isEmpty)
            if refresh {
              if result == .noLocalWrites { await reservation.acquire() }
              for item in opened where root == vault && isOpen(item.path) {
                if let destination = item.destination { item.note.renamedTo = destination }
              }
              didInstallSync(vault, folder: entry.folder, preview: preview, applied: preview.plan)
            }
            reservation.release()
            guard root == vault else { return }
            guard SavedPair.generation == snapshot else {
              awaitingSync = true
              break
            }
            guard result != .deferred else {
              automaticSyncResults[entry.folder] = "Awaiting sync"
              awaitingSync = true
              break
            }
            if syncGeneration == generation && !dirty {
              automaticSyncResults[entry.folder] = [syncedMessage, skipped].compactMap { $0 }
                .joined(separator: " · ")
            } else {
              automaticSyncResults[entry.folder] = "Awaiting sync"
              awaitingSync = true
            }
            let sessions = openNotes.values.compactMap { $0.liveSession }
            liveRevision = UUID()
            if !sessions.isEmpty, let snapshot = await client.operation(for: preview.plan.target) {
              Task {
                for session in sessions {
                  try? await session.retireIfCovered(
                    by: preview.plan, share: entry.pair.share,
                    snapshot: snapshot)
                }
              }
            }
            if refresh, !once {
              try await refreshSyncIndex(vault, account: account, alreadyPolling: true)
              break
            }
          } catch {
            guard snapshot == SavedPair.generation else { continue poll }
            engines[entry.pair.share] = nil
            guard root == vault, !Task.isCancelled else { return }
            let message = label + " · " + error.localizedDescription
            automaticSyncResults[entry.folder] = message
            automaticSyncWarnings[entry.folder] = message
          }
        }
        if root == vault && !Task.isCancelled && snapshot == SavedPair.generation {
          publishSyncStatus(awaitingSync ? "Awaiting sync" : syncedMessage, paused: paused)
        }
      } catch {
        if root == vault && !Task.isCancelled && snapshot == SavedPair.generation {
          automaticSyncResults.removeAll()
          syncNeedsAttention = true
          syncMessage = error.localizedDescription
        }
      }
    } while !once && !Task.isCancelled && root == vault
  }

  func canSync(_ vault: URL, now: ContinuousClock.Instant = .now) -> Bool {
    now >= resumeLiveSyncAt && !Task.isCancelled && root == vault && !locked && !dirty
      && !noteSheetOpen && action == nil
      && !openNotes.values.contains { $0.composer?.liveComposing == true }
      && index.drafts.isEmpty && error == nil && index.draftsUnchanged(in: vault)
  }
}

extension SavedPair {
  @MainActor private static var polledEntries:
    [String: (generation: UUID, read: ContinuousClock.Instant, entries: [SavedPair])] = [:]

  /// Polling checks connections twice per share every few seconds. Every change
  /// made in this app goes through `store`, which replaces `generation`, so reuse
  /// the last Keychain read until then, and re-read at least once a minute (#121).
  @MainActor static func polled(_ root: URL) async throws -> [SavedPair] {
    let account = try SyncIdentity.account(root)
    if let cached = polledEntries[account], cached.generation == generation,
      cached.read.duration(to: .now) < .seconds(60)
    {
      return cached.entries
    }
    let before = generation
    let entries = try await Task.detached(priority: .utility) {
      try saved(account: account)
    }.value
    guard before == generation, try SyncIdentity.account(root) == account else {
      throw SyncFault.busy
    }
    try updateScopes(root, entries)
    polledEntries[account] = (generation, .now, entries)
    return entries
  }
}
