import SwiftUI

/// Signs this device in to a Cairn server account, lists its shares and
/// signed-in devices, and links paired credentials so they can be revoked.
struct AccountView: View {
  let connections: [SavedPair]
  @State private var serverText: String
  @State private var email = ""
  @State private var password = ""
  @State private var label = AccountView.defaultLabel
  @State private var user: AccountUser?
  @State private var sessions: [AccountSessionInfo] = []
  @State private var shares: [AccountShare] = []
  @State private var message: String?
  @State private var error: String?
  @State private var busy = false
  @State private var revoking: AccountSessionInfo?
  @State private var signingOut = false

  init(server: URL?, connections: [SavedPair]) {
    self.connections = connections
    _serverText = State(
      initialValue: server.flatMap { try? AccountKeychain.origin($0) }
        ?? connections.first.flatMap { try? AccountKeychain.origin($0.pair.server) } ?? "")
  }

  static var platform: String {
    #if os(macOS)
      "macOS"
    #else
      "iOS"
    #endif
  }

  static var defaultLabel: String {
    let host = ProcessInfo.processInfo.hostName
      .replacingOccurrences(of: ".local", with: "")
    return host.isEmpty ? "Cairn on " + platform : String(host.prefix(64))
  }

  private var server: URL? {
    URL(string: serverText.trimmingCharacters(in: .whitespaces)).flatMap {
      (try? AccountKeychain.origin($0)) == nil ? nil : $0
    }
  }

  private var local: [SavedPair] {
    guard let origin = server.flatMap({ try? AccountKeychain.origin($0) }) else { return [] }
    return connections.filter {
      $0.pendingToken == nil && (try? AccountKeychain.origin($0.pair.server)) == origin
    }
  }

  var body: some View {
    Form {
      if let user, let server {
        Section("Account") {
          LabeledContent("Signed in as", value: user.name)
          Text(user.email).font(.caption).textSelection(.enabled)
          LabeledContent("Server", value: server.absoluteString).font(.caption)
          Button("Sign out…", role: .destructive) { signingOut = true }
        }
        Section {
          Button("Link \(local.count) connection\(local.count == 1 ? "" : "s") to this account") {
            linkAll(server)
          }.disabled(local.isEmpty)
        } header: {
          Text("This device")
        } footer: {
          Text(
            "Linking lets you revoke this device’s sync access from another signed-in device or the web console. Encryption keys stay on this device."
          ).font(.caption)
        }
        Section {
          if shares.isEmpty {
            Text("No linked shares yet.").foregroundStyle(.secondary)
          }
          ForEach(shares) { share in
            VStack(alignment: .leading, spacing: 2) {
              Text(share.name ?? String(share.share.prefix(12)) + "…")
              Text(summary(share)).font(.caption).foregroundStyle(.secondary)
            }
          }
        } header: {
          Text("Shares in your account")
        } footer: {
          Text(
            "To add a share on this device, pair it or accept an invitation. The server never holds folder keys."
          ).font(.caption)
        }
        Section("Signed-in devices") {
          ForEach(sessions) { session in
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(session.label + (session.current ? " · This device" : ""))
                Text(
                  session.platform + " · "
                    + (session.active
                      ? "Active "
                        + Date(timeIntervalSince1970: TimeInterval(session.seen))
                        .formatted(.relative(presentation: .named))
                      : session.revoked == nil ? "Signed out" : "Revoked")
                ).font(.caption).foregroundStyle(.secondary)
              }
              Spacer()
              if session.active && !session.current {
                Button("Revoke", role: .destructive) { revoking = session }
              }
            }
          }
        }
      } else {
        Section {
          TextField("Server", text: $serverText)
            .textContentType(.URL)
            .autocorrectionDisabled()
          TextField("Email", text: $email)
            .textContentType(.username)
            .autocorrectionDisabled()
          SecureField("Password", text: $password)
            .textContentType(.password)
          TextField("Device name", text: $label)
          Button("Sign in") { signIn() }
            .disabled(server == nil || email.isEmpty || password.isEmpty || busy)
        } header: {
          Text("Sign in")
        } footer: {
          Text(
            "Use the account an administrator created in the server console. Signing in does not grant sync access by itself."
          ).font(.caption)
        }
      }
      if busy { ProgressView() }
      if let message { Text(message).font(.caption) }
      if let error { Text(error).foregroundStyle(.red) }
    }
    .formStyle(.grouped)
    .navigationTitle("Cairn account")
    .disabled(busy)
    .confirmationDialog(
      "Revoke \(revoking?.label ?? "device")?",
      isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
      titleVisibility: .visible
    ) {
      Button("Revoke now", role: .destructive) {
        if let session = revoking, let server { revoke(session, server) }
        revoking = nil
      }
      Button("Cancel", role: .cancel) { revoking = nil }
    } message: {
      Text(
        "It is signed out at once and its linked member and device credentials stop syncing. Owner credentials stay active; transfer ownership to replace them."
      )
    }
    .confirmationDialog(
      "Sign out of this account?", isPresented: $signingOut, titleVisibility: .visible
    ) {
      Button("Sign out, keep syncing") { signOut(credentials: false) }
      Button("Sign out and stop linked sync access", role: .destructive) {
        signOut(credentials: true)
      }
    }
    .task { await load() }
  }

  private func summary(_ share: AccountShare) -> String {
    let here = connections.contains { $0.pair.share == share.share }
    let roles = Set(share.devices.map(\.role)).sorted().joined(separator: ", ")
    return (share.kind == "folder" ? "Shared folder" : "Private vault") + " · " + roles + " · "
      + (here ? "On this device" : "\(share.devices.count) other device(s)")
  }

  private func run(_ work: @escaping @MainActor () async throws -> Void) {
    busy = true
    error = nil
    Task { @MainActor in
      defer { busy = false }
      do { try await work() } catch AccountFault.signedOut {
        user = nil
        error = AccountFault.signedOut.localizedDescription
      } catch { self.error = error.localizedDescription }
    }
  }

  private func load() async {
    guard let server, let signedIn = await AccountClient.shared.user(server) else { return }
    user = signedIn
    run { try await refresh(server) }
  }

  private func refresh(_ server: URL) async throws {
    sessions = try await AccountClient.shared.sessions(server)
    shares = try await AccountClient.shared.shares(server)
  }

  private func signIn() {
    guard let server else { return }
    let (email, password, label) = (email, password, label)
    run {
      user = try await AccountClient.shared.signIn(
        server: server, email: email, password: password,
        label: label.isEmpty ? Self.defaultLabel : label, platform: Self.platform)
      self.password = ""
      try await refresh(server)
    }
  }

  private func linkAll(_ server: URL) {
    let pairs = local.map(\.pair)
    run {
      for pair in pairs { try await AccountClient.shared.link(pair) }
      message = "Linked \(pairs.count) connection(s)."
      try await refresh(server)
    }
  }

  private func revoke(_ session: AccountSessionInfo, _ server: URL) {
    run {
      let result = try await AccountClient.shared.revoke(server, session: session.id)
      message =
        "Revoked \(session.label). Stopped \(result.denied.count) credential(s)."
        + (result.retained.isEmpty
          ? "" : " Kept \(result.retained.count) owner credential(s).")
      try await refresh(server)
    }
  }

  private func signOut(credentials: Bool) {
    guard let server else { return }
    run {
      defer {
        user = nil
        sessions = []
        shares = []
      }
      try await AccountClient.shared.signOut(server, credentials: credentials)
      message = "Signed out."
    }
  }
}
