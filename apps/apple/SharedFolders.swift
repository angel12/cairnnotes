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

extension Library {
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

  // A refresh task runs a single pass. Foreground polling also rescans disk
  // so external edits are detected without a change to the editor generation.
  func watchShares(
    _ vault: URL, interval: Duration = .seconds(5), once: Bool = false,
    allowed: @MainActor () -> Bool = { true }
  ) async {
    var engines: [String: (SavedPair, VaultSync)] = [:]
    repeat {
      if !once {
        do { try await Task.sleep(for: interval) } catch { return }
      }
      guard allowed(), canSync(vault) else { continue }
      do {
        let account = try SyncIdentity.account(vault)
        if !once && needsSyncReload(account) {
          open(vault, select: selection, liveSync: true)
          continue
        }
        guard Self.pollingVaults.insert(account).inserted else { continue }
        defer { Self.pollingVaults.remove(account) }
        let entries = try SavedPair.read(vault).filter { $0.live == true && $0.pendingToken == nil }
        engines = engines.filter { entries.contains($0.value.0) }
        guard !entries.isEmpty else { continue }
        defer { syncProgress = nil }
        var issues: [String] = []
        let snapshot = SavedPair.generation
        for (index, entry) in entries.enumerated() {
          guard allowed(), canSync(vault), snapshot == SavedPair.generation else {
            issues.append("Sync paused")
            break
          }
          let generation = syncGeneration
          let current = revision
          let label = entry.folder.isEmpty ? "Entire vault" : entry.folder
          syncProgress = Double(index) / Double(entries.count)
          syncMessage = "Checking " + label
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
            guard allowed(), canSync(vault), current == revision, generation == syncGeneration,
              try SavedPair.read(vault).contains(entry)
            else {
              issues.append("Sync paused")
              break
            }
            guard preview.liveSafe else {
              issues.append("Review changes · " + label)
              continue
            }
            if preview.plan.changes.isEmpty && !preview.needsBaseline { continue }
            try entry.checkFolder(vault)
            syncProgress = (Double(index) + 0.5) / Double(entries.count)
            syncMessage = "Syncing " + label + " · \(preview.plan.changes.count) changes"
            busy = true
            defer { busy = false }
            try await client.apply(preview.plan)
            let session = liveSession
            liveRevision = UUID()
            if let session, let snapshot = await client.operation(for: preview.plan.target) {
              Task {
                try? await session.retireIfCovered(
                  by: preview.plan, share: entry.pair.share,
                  snapshot: snapshot)
              }
            }
            if preview.plan.local != preview.plan.output {
              didInstallSync(vault)
              if !once {
                busy = false
                let prefix = entry.folder.isEmpty ? "" : entry.folder + "/"
                func follow(_ path: String) -> String {
                  guard path.hasPrefix(prefix),
                    let next = preview.moves[String(path.dropFirst(prefix.count))]
                  else { return path }
                  return prefix + next
                }
                tabs = tabs.map { follow($0) }
                if let reference { self.reference = follow(reference) }
                open(vault, select: selection.map { follow($0) }, liveSync: true)
                break
              }
            }
          } catch {
            engines[entry.pair.share] = nil
            issues.append(label + " · " + error.localizedDescription)
          }
        }
        if root == vault && !Task.isCancelled {
          syncNeedsAttention = !issues.isEmpty
          syncMessage =
            issues.isEmpty
            ? "Synced · " + Date().formatted(date: .omitted, time: .shortened)
            : issues.joined(separator: " · ")
        }
      } catch {
        if root == vault && !Task.isCancelled {
          syncNeedsAttention = true
          syncMessage = error.localizedDescription
        }
      }
    } while !once && !Task.isCancelled && root == vault
  }

  func canSync(_ vault: URL, now: ContinuousClock.Instant = .now) -> Bool {
    now >= resumeLiveSyncAt && !Task.isCancelled && root == vault && !locked && !dirty
      && !noteSheetOpen && action == nil
      && index.drafts.isEmpty && error == nil
  }
}
