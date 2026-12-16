#if os(macOS)
  import SwiftUI

  struct AgentSettings: View {
    @ObservedObject var library: Library
    let root: URL
    private var store: AgentStore { AgentStore(disk: VaultDisk(root: root)) }
    @State private var grants: [AgentGrant] = []
    @State private var entries: [AgentEntry] = []
    @State private var name = ""
    @State private var folder = ""
    @State private var create = false
    @State private var append = false
    @State private var error: String?
    @State private var selected: String?
    @State private var copied: String?
    @State private var undo: AgentEntry?

    var body: some View {
      VStack(spacing: 0) {
        HStack {
          Label("AI Agents", systemImage: "person.badge.key").font(.title2.bold())
          Spacer()
          Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
          Button("Done") { library.action = nil }.keyboardShortcut(.cancelAction)
        }.padding()
        Divider()
        HSplitView {
          VStack(alignment: .leading) {
            Text("Access").font(.headline)
            List(selection: $selected) {
              ForEach(grants) { grant in
                VStack(alignment: .leading) {
                  Text(grant.name).fontWeight(.medium)
                  Text(
                    grant.active
                      ? (grant.folder.isEmpty ? "Entire vault" : grant.folder) : "Revoked"
                  )
                  .font(.caption).foregroundStyle(.secondary)
                }.tag(grant.id)
              }
            }
            Divider()
            Text("New connection").font(.headline)
            TextField("Agent name", text: $name)
            Picker("Read", selection: $folder) {
              Text("Entire vault").tag("")
              ForEach(library.index.folders, id: \.self) { Text($0).tag($0) }
            }
            Toggle("Propose new notes", isOn: $create)
            Toggle("Propose appends", isOn: $append)
            Text("Agents can read all saved Markdown in this folder. Every change requires review.")
              .font(.caption).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
            Button("Grant access") {
              do {
                let grant = try store.grant(
                  name: name, folder: folder, create: create, append: append)
                selected = grant.id
                name = ""
                create = false
                append = false
                refresh()
              } catch { self.error = error.localizedDescription }
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          }.padding().frame(minWidth: 225, idealWidth: 245, maxWidth: 320)
          if let grant = grants.first(where: { $0.id == selected }) {
            VStack(alignment: .leading, spacing: 12) {
              Text(grant.name).font(.title2.bold())
              if grant.active {
                Text(
                  [
                    grant.folder.isEmpty ? "Entire vault" : grant.folder, "Read",
                    grant.create ? "Propose creation" : nil, grant.append ? "Propose append" : nil,
                  ]
                  .compactMap { $0 }.joined(separator: " · ")
                ).foregroundStyle(.secondary)
                HStack {
                  Button(copied == grant.id ? "Copied MCP arguments" : "Copy MCP arguments") {
                    do {
                      let args = [
                        "--vault", try store.scope(grant.folder).path, "--grant",
                        store.directory(grant).path, "mcp",
                      ]
                      let data = try JSONEncoder().encode(args)
                      NSPasteboard.general.clearContents()
                      NSPasteboard.general.setString(
                        String(decoding: data, as: UTF8.self), forType: .string)
                      copied = grant.id
                    } catch { self.error = error.localizedDescription }
                  }
                  Button("Revoke", role: .destructive) {
                    do {
                      try store.revoke(grant)
                      refresh()
                    } catch { self.error = error.localizedDescription }
                  }
                }
              } else {
                Text("Revoked · prior changes can still be undone.")
              }
              Divider()
              Text("Review and activity").font(.headline)
              if entries.isEmpty {
                ContentUnavailableView(
                  "No requests", systemImage: "tray",
                  description: Text("Refresh after the agent submits a proposal."))
              } else {
                ScrollView {
                  LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(entries) { entry in
                      row(entry)
                      Divider()
                    }
                  }
                }
              }
            }.padding().frame(
              minWidth: 420, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          } else {
            ContentUnavailableView(
              "Choose a connection", systemImage: "person.badge.key",
              description: Text(
                "Grant access to a folder, then copy the arguments to your MCP client.")
            )
            .frame(minWidth: 420)
          }
        }
        if let error {
          HStack {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            Spacer()
            Button("Dismiss") { self.error = nil }
          }.padding()
        }
      }.frame(minWidth: 720, idealWidth: 820, minHeight: 540, idealHeight: 610)
        .onAppear { refresh() }
        .onChange(of: selected) { refresh() }
        .alert(
          "Undo approved change?",
          isPresented: Binding(get: { undo != nil }, set: { if !$0 { undo = nil } }),
          presenting: undo
        ) { entry in
          Button("Undo", role: .destructive) { decide(entry, .undo) }
          Button("Cancel", role: .cancel) {}
        } message: { entry in
          Text(
            entry.request.operation == .create
              ? "Move \(entry.shownPath) to Trash."
              : "Remove the approved suffix from \(entry.shownPath).")
        }
    }

    @ViewBuilder private func row(_ entry: AgentEntry) -> some View {
      let request = entry.request
      VStack(alignment: .leading, spacing: 7) {
        Text("\(request.operation.rawValue.capitalized) · \(entry.shownPath)").font(.headline)
          .textSelection(.enabled)
        Text("\(request.phase.rawValue.capitalized) · \(entry.date.formatted())").font(.caption)
          .foregroundStyle(.secondary)
        Text(verbatim: request.id).font(.caption.monospaced()).foregroundStyle(.secondary)
          .textSelection(.enabled)
        if request.phase == .pending {
          Text(verbatim: request.text).font(.system(.body, design: .monospaced))
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(10).background(
              .quaternary, in: RoundedRectangle(cornerRadius: 6))
          HStack {
            Button("Approve") { decide(entry, .approve) }.disabled(!entry.grant.active)
            Button("Reject") { decide(entry, .reject) }
          }
        } else {
          DisclosureGroup("Request text") { Text(verbatim: request.text).textSelection(.enabled) }
          if request.phase == .applied { Button("Undo…") { undo = entry } }
          if request.phase == .applying || request.phase == .undoing {
            Button("Check interrupted change against disk") { decide(entry, .reconcile) }
          }
        }
      }
    }

    private func refresh() {
      error = nil
      entries = []
      do {
        var warnings: [String] = []
        grants = try store.grants(warnings: &warnings)
        if !grants.contains(where: { $0.id == selected }) { selected = grants.first?.id }
        if let grant = grants.first(where: { $0.id == selected }) {
          entries = try store.history(grant, warnings: &warnings)
        }
        if !warnings.isEmpty {
          let more = warnings.count > 3 ? "\nAnd \(warnings.count - 3) more warnings." : ""
          error = warnings.prefix(3).joined(separator: "\n") + more
        }
      } catch { self.error = error.localizedDescription }
    }

    private func decide(_ entry: AgentEntry, _ decision: AgentStore.Decision) {
      do {
        let changesNote = decision == .approve || decision == .undo
        if changesNote && Library.agentReviewBlocked(root, target: entry.path) {
          throw VaultIssue("Resolve drafts and finish edits in other vault windows first.")
        }
        try store.decide(entry, decision)
        if changesNote {
          library.action = nil
          library.reloadAgentChange(root, path: entry.path)
        } else {
          refresh()
        }
      } catch {
        refresh()
        self.error = error.localizedDescription
      }
    }
  }
#endif
