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
            !code.isEmpty || !ShareMember.hasVisibleContent(label)
              || label.utf8.count > 100
              || label.unicodeScalars.contains(where: ShareMember.isBidiControl))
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
  // Poll only for opted-in shares while the workspace is foregrounded. Never
  // lock the editor during the network check or while waiting for connectivity.
  func watchShares(_ vault: URL, interval: Duration = .seconds(5)) async {
    var observed: [String: String] = [:]
    var pending = Set<String>()
    var entries: [SavedPair] = []
    var snapshot: UUID?
    var retryAt = ContinuousClock.now
    while !Task.isCancelled && root == vault {
      do { try await Task.sleep(for: interval) } catch { return }
      guard canSync(vault) else { continue }
      do {
        let account = try SyncIdentity.account(vault)
        if needsSyncReload(account) {
          open(vault, select: selection, liveSync: true)
          continue
        }
        guard Self.pollingVaults.insert(account).inserted else { continue }
        defer { Self.pollingVaults.remove(account) }
        if snapshot != SavedPair.generation || ContinuousClock.now >= retryAt {
          entries = try SavedPair.read(vault).filter {
            $0.live == true && $0.pair.folderOnly == true
          }
          if snapshot != SavedPair.generation { observed.removeAll() }
          snapshot = SavedPair.generation
          for id in pending { observed[id] = nil }
          retryAt = .now.advanced(by: .seconds(60))
        }
        let active = Set(entries.map { $0.pair.share })
        pending.formIntersection(active)
        observed = observed.filter { active.contains($0.key) }
        for entry in entries {
          guard canSync(vault), snapshot == SavedPair.generation else { break }
          let pair = entry.pair
          let id = pair.share
          let generation = syncGeneration
          let current = revision
          do {
            try entry.checkFolder(vault)
            let report = try await pair.membership()
            let signature = "\(report.version)/\(report.head)/\(generation)/\(current)"
            guard observed[id] != signature else { continue }
            guard canSync(vault), current == revision else { break }
            let client = try VaultSync(
              root: vault, scope: entry.folder, pair: pair, keys: pair.keys(report),
              expectedIdentity: entry.folderIdentity)
            let preview = try await client.preview()
            guard canSync(vault), current == revision, generation == syncGeneration,
              try SavedPair.read(vault).contains(entry)
            else { break }
            observed[id] = signature
            guard preview.liveSafe else {
              pending.insert(id)
              syncMessage = "Review changes · " + entry.folder
              continue
            }
            pending.remove(id)
            if preview.plan.changes.isEmpty && !preview.needsBaseline {
              if pending.isEmpty { syncMessage = "Live sync · up to date" }
              continue
            }
            try entry.checkFolder(vault)
            busy = true
            defer { busy = false }
            try await client.apply(preview.plan)
            syncMessage =
              pending.isEmpty ? "Live sync · " + entry.folder : "Some folders need review"
            if preview.plan.local != preview.plan.output {
              didInstallSync(vault)
              busy = false
              open(vault, select: selection, liveSync: true)
              break
            }
          } catch SyncFault.busy {
            observed[id] = nil
            continue
          } catch {
            observed[id] = nil
            pending.insert(id)
            if root == vault { syncMessage = entry.folder + " · " + error.localizedDescription }
          }
        }
      } catch { syncMessage = error.localizedDescription }
    }
  }

  func canSync(_ vault: URL, now: ContinuousClock.Instant = .now) -> Bool {
    now >= resumeLiveSyncAt && !Task.isCancelled && root == vault && !locked && !dirty
      && !noteSheetOpen && action == nil
      && index.drafts.isEmpty && error == nil
  }
}
