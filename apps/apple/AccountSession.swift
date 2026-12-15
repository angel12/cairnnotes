import Foundation
import Security

/// Phase 7.2 native account sign-in against a Cairn server's console accounts.
/// Account tokens never authorize sync. They list shares, manage sessions and
/// link this device's existing share credentials so a lost device can be cut off.
/// Tokens live only in this device's Keychain and are never logged.
struct AccountUser: Codable, Equatable, Sendable {
  let id: String
  let name: String
  let email: String
  let admin: Bool
}

struct AccountTokens: Codable, Equatable, Sendable {
  let session: String
  let access: String
  let refresh: String
  let accessExpires: Int64
  let refreshExpires: Int64
  var user: AccountUser?

  /// Refresh slightly early so a request never races the server's expiry.
  func needsRefresh(at now: Date = .now) -> Bool {
    Double(accessExpires) - 30 <= now.timeIntervalSince1970
  }
}

struct AccountSessionInfo: Codable, Identifiable, Equatable, Sendable {
  let id: String
  let label: String
  let platform: String
  let created: Int64
  let seen: Int64
  let revoked: Int64?
  let active: Bool
  let current: Bool
}

struct AccountShare: Codable, Identifiable, Equatable, Sendable {
  struct Device: Codable, Equatable, Sendable {
    let hash: String
    let role: String
    let label: String?
    let thisDevice: Bool
  }
  let share: String
  let name: String?
  let kind: String
  let devices: [Device]
  var id: String { share }
}

struct AccountRevocation: Codable, Equatable, Sendable {
  let sessions: Int
  let denied: [String]
  let retained: [String]
}

enum AccountField: Sendable {
  case text(String)
  case flag(Bool)
  var json: Any {
    switch self {
    case .text(let value): value
    case .flag(let value): value
    }
  }
}

enum AccountFault: LocalizedError, Equatable {
  case signedOut
  case invalidServer
  case http(Int)
  var errorDescription: String? {
    switch self {
    case .signedOut: "Signed out of this server. Sign in again."
    case .invalidServer: "Use an HTTPS server address, or the local test server."
    case .http(401): "Check your email and password."
    case .http(403): "This server does not offer account sign-in, or access was refused."
    case .http(404): "That session no longer exists."
    case .http(409): "This credential is linked elsewhere or was revoked. Ask an administrator."
    case .http(429): "Too many attempts. Wait a minute and try again."
    case .http(let code): "Account server returned HTTP \(code)."
    }
  }
}

enum AccountKeychain {
  static let service = "com.cairnnotes.account.v1"

  /// One account per server origin, so a path or trailing slash cannot split it.
  static func origin(_ server: URL) throws -> String {
    guard let scheme = server.scheme, let host = server.host, !host.isEmpty,
      server.user == nil, server.password == nil, server.port != 0,
      scheme == "https" || (scheme == "http" && host == "127.0.0.1")
    else { throw AccountFault.invalidServer }
    return scheme + "://" + host + (server.port.map { ":\($0)" } ?? "")
  }

  private static func query(_ origin: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: origin,
    ]
  }

  static func read(_ origin: String) -> AccountTokens? {
    var attributes = query(origin)
    attributes[kSecReturnData as String] = true
    var value: CFTypeRef?
    guard SecItemCopyMatching(attributes as CFDictionary, &value) == errSecSuccess,
      let data = value as? Data
    else { return nil }
    return try? JSONDecoder().decode(AccountTokens.self, from: data)
  }

  static func write(_ origin: String, _ tokens: AccountTokens?) throws {
    let attributes = query(origin)
    guard let tokens else {
      let status = SecItemDelete(attributes as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw VaultIssue("Cannot update Keychain (\(status)).")
      }
      return
    }
    let data = try JSONEncoder().encode(tokens)
    var status = SecItemUpdate(
      attributes as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
      var add = attributes
      add[kSecValueData as String] = data
      add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      status = SecItemAdd(add as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw VaultIssue("Cannot update Keychain (\(status)).") }
  }
}

/// Serializes token use per server. Refresh tokens rotate on every use and the
/// server revokes a session when a spent one returns, so two overlapping
/// refreshes must share one request.
actor AccountClient {
  static let shared = AccountClient()

  private var refreshing: [String: Task<AccountTokens, Error>] = [:]
  private let session: URLSession
  private let store: @Sendable (String) -> AccountTokens?
  private let save: @Sendable (String, AccountTokens?) throws -> Void

  init(
    session: URLSession = URLSession(configuration: .ephemeral),
    store: @escaping @Sendable (String) -> AccountTokens? = { AccountKeychain.read($0) },
    save: @escaping @Sendable (String, AccountTokens?) throws -> Void = {
      try AccountKeychain.write($0, $1)
    }
  ) {
    self.session = session
    self.store = store
    self.save = save
  }

  static func endpoint(_ server: URL) throws -> URL {
    guard let url = URL(string: try AccountKeychain.origin(server) + "/v1/account") else {
      throw AccountFault.invalidServer
    }
    return url
  }

  static func request(_ server: URL, bearer: String?, body: [String: AccountField]) throws
    -> URLRequest
  {
    var request = URLRequest(url: try endpoint(server), timeoutInterval: 30)
    request.httpMethod = "POST"
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("1", forHTTPHeaderField: "X-Cairn-Account")
    if let bearer { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
    request.httpBody = try JSONSerialization.data(withJSONObject: body.mapValues(\.json))
    return request
  }

  private static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
  }()

  private func post<T: Decodable>(_ server: URL, bearer: String?, _ body: [String: AccountField])
    async throws -> T
  {
    let (data, response) = try await session.data(
      for: Self.request(server, bearer: bearer, body: body), delegate: NoRedirect())
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else { throw AccountFault.http(status) }
    return try Self.decoder.decode(T.self, from: data)
  }

  func user(_ server: URL) -> AccountUser? {
    (try? AccountKeychain.origin(server)).flatMap(store)?.user
  }

  @discardableResult
  func signIn(server: URL, email: String, password: String, label: String, platform: String)
    async throws -> AccountUser
  {
    let origin = try AccountKeychain.origin(server)
    let tokens: AccountTokens = try await post(
      server, bearer: nil,
      [
        "action": .text("signin"), "email": .text(email), "password": .text(password),
        "label": .text(label), "platform": .text(platform),
      ])
    try save(origin, tokens)
    guard let user = tokens.user else { throw AccountFault.signedOut }
    return user
  }

  private func renew(_ server: URL, origin: String, from tokens: AccountTokens) async throws
    -> AccountTokens
  {
    if let task = refreshing[origin] {
      let fresh = try await task.value
      guard fresh.session == tokens.session else { throw AccountFault.signedOut }
      return fresh
    }
    let task = Task<AccountTokens, Error> {
      do {
        var fresh: AccountTokens = try await post(
          server, bearer: nil, ["action": .text("refresh"), "refresh": .text(tokens.refresh)])
        guard store(origin)?.session == tokens.session else { throw AccountFault.signedOut }
        fresh.user = tokens.user
        try save(origin, fresh)
        return fresh
      } catch AccountFault.http(let code) where code == 401 || code == 400 {
        if store(origin)?.session == tokens.session { try? save(origin, nil) }
        throw AccountFault.signedOut
      }
    }
    refreshing[origin] = task
    defer { refreshing[origin] = nil }
    return try await task.value
  }

  /// Sends an authenticated action, refreshing once on expiry or rejection.
  func call<T: Decodable>(_ server: URL, _ action: String, _ fields: [String: AccountField] = [:])
    async throws -> T
  {
    let origin = try AccountKeychain.origin(server)
    guard var tokens = store(origin) else { throw AccountFault.signedOut }
    var body = fields
    body["action"] = .text(action)
    if tokens.needsRefresh() { tokens = try await renew(server, origin: origin, from: tokens) }
    do {
      return try await post(server, bearer: tokens.access, body)
    } catch AccountFault.http(401) {
      // Another task may already have rotated; use the newest stored pair.
      guard let latest = store(origin), latest.session == tokens.session else {
        throw AccountFault.signedOut
      }
      let fresh =
        latest.access == tokens.access
        ? try await renew(server, origin: origin, from: latest) : latest
      return try await post(server, bearer: fresh.access, body)
    }
  }

  func sessions(_ server: URL) async throws -> [AccountSessionInfo] {
    struct Reply: Decodable { let sessions: [AccountSessionInfo] }
    let reply: Reply = try await call(server, "sessions")
    return reply.sessions
  }

  func shares(_ server: URL) async throws -> [AccountShare] {
    struct Reply: Decodable { let shares: [AccountShare] }
    let reply: Reply = try await call(server, "shares")
    return reply.shares
  }

  func revoke(_ server: URL, session id: String) async throws -> AccountRevocation {
    try await call(server, "revoke", ["id": .text(id)])
  }

  /// Ends this session. With `credentials`, linked share credentials stop too.
  func signOut(_ server: URL, credentials: Bool) async throws {
    let origin = try AccountKeychain.origin(server)
    let signingOut = store(origin)?.session
    defer { if store(origin)?.session == signingOut { try? save(origin, nil) } }
    let _: AccountRevocation = try await call(
      server, "signout", ["credentials": .flag(credentials)])
  }

  /// Links a paired credential to this device's session by proving possession.
  func link(_ pair: SyncPair) async throws {
    struct Reply: Decodable { let share: String }
    let _: Reply = try await call(
      pair.server, "link", ["share": .text(pair.share), "token": .text(pair.token)])
  }

  /// Best effort after pairing: silently skips servers this device is not signed in to.
  func linkIfSignedIn(_ pair: SyncPair) async {
    guard pair.invitation != true, let origin = try? AccountKeychain.origin(pair.server),
      store(origin) != nil
    else { return }
    try? await link(pair)
  }
}
