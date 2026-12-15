import CryptoKit
import Foundation

/// The encrypted transport also carries the chunk and commit records of a vault snapshot.
/// A room lineage and a complete Yrs update. Stored in the encrypted manifest
/// as content-addressed parts, independently of the visible Markdown bytes.
struct SyncDocument: Codable, Equatable, Sendable {
  let lineage: UUID
  let state: Data
}

struct SyncRevision: Codable, Equatable, Sendable {
  let fileID: UUID
  let path: String
  let bytes: Data
  var document: SyncDocument? = nil
}

enum SyncFault: Error, Equatable {
  case invalidConfiguration, invalidResponse, tooLarge, busy, historyChanged
  case http(Int)
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

/// One owner per local share directory. The directory must be outside the vault.
actor PrivateSync {
  enum Access: String, Sendable { case viewer, editor }
  private(set) var access: Access?
  private(set) var supportsRetention = false
  private let keys: [SymmetricKey]
  private var epoch: Int? { keys.indices.last }
  private struct Envelope: Codable, Equatable {
    let id: String
    let data: Data
  }

  private struct Cursor: Codable, Equatable {
    var id = "start"
    var sequence = 0
    var first: Int?
  }

  private let base: URL
  private let token: String
  private let share: String
  private let key: SymmetricKey
  private let directory: URL
  private let session = URLSession(configuration: .ephemeral)
  private var running = false
  private var queue: [Envelope]
  private var cursor: Cursor

  init(root: URL, port: UInt16, share: String, token: String, key: SymmetricKey) throws {
    var loopback = URLComponents()
    loopback.scheme = "http"
    loopback.host = "127.0.0.1"
    loopback.port = Int(port)
    guard let server = loopback.url else { throw SyncFault.invalidConfiguration }
    try self.init(root: root, server: server, share: share, token: token, key: key)
  }

  init(
    root: URL, server: URL, share: String, token: String, key: SymmetricKey,
    keys: [Data] = []
  ) throws {
    guard share.utf8.count == 32, share.utf8.allSatisfy({ "0123456789abcdef".utf8.contains($0) }),
      token.utf8.count == 64, token.utf8.allSatisfy({ "0123456789abcdefABCDEF".utf8.contains($0) }),
      key.bitCount == 256, server.host != nil, server.user == nil, server.password == nil,
      server.query == nil, server.fragment == nil, server.port != 0,
      server.scheme == "https" || (server.scheme == "http" && server.host == "127.0.0.1")
    else { throw SyncFault.invalidConfiguration }
    self.base = server.appending(path: "v1/shares/\(share)")
    self.keys = keys.map { SymmetricKey(data: $0) }
    self.share = share
    self.token = token
    self.key = key
    directory = root.appending(path: share)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let outbox = directory.appending(path: "outbox.json")
    let position = directory.appending(path: "cursor.json")
    queue =
      FileManager.default.fileExists(atPath: outbox.path)
      ? try JSONDecoder().decode([Envelope].self, from: Data(contentsOf: outbox)) : []
    cursor =
      FileManager.default.fileExists(atPath: position.path)
      ? try JSONDecoder().decode(Cursor.self, from: Data(contentsOf: position)) : Cursor()
  }

  /// A different window may have advanced the share since this actor loaded.
  /// Reject a stale actor before it can replace a newer cursor or queue.
  func checkOwnership() throws {
    let outbox = directory.appending(path: "outbox.json")
    let position = directory.appending(path: "cursor.json")
    let storedQueue =
      FileManager.default.fileExists(atPath: outbox.path)
      ? try JSONDecoder().decode([Envelope].self, from: Data(contentsOf: outbox)) : []
    let storedCursor =
      FileManager.default.fileExists(atPath: position.path)
      ? try JSONDecoder().decode(Cursor.self, from: Data(contentsOf: position)) : Cursor()
    guard queue == storedQueue, cursor == storedCursor else { throw SyncFault.historyChanged }
  }

  private func context(_ id: String) -> Data { Data("cairn/v1/\(share)/\(id)".utf8) }

  private func open(_ envelope: Envelope) throws -> SyncRevision {
    var data = envelope.data
    var material = key
    if epoch != nil {
      guard data.count >= 4 else { throw SyncFault.invalidResponse }
      let index = data.prefix(4).reduce(0) { $0 * 256 + Int($1) }
      guard keys.indices.contains(index) else { throw SyncFault.invalidResponse }
      material = keys[index]
      data = Data(data.dropFirst(4))
    }
    let box = try AES.GCM.SealedBox(combined: data)
    let plain = try AES.GCM.open(box, using: material, authenticating: context(envelope.id))
    return try JSONDecoder().decode(SyncRevision.self, from: plain)
  }

  private func persist(_ next: [Envelope]) throws {
    try JSONEncoder().encode(next).write(
      to: directory.appending(path: "outbox.json"), options: stateWrite)
    queue = next
  }

  var pending: Int { queue.count }
  var received: Int { cursor.sequence }
  var firstSequence: Int { cursor.first ?? 1 }
  var headID: String { cursor.id }

  private func envelope(at sequence: Int) throws -> Envelope {
    guard sequence >= firstSequence, sequence <= cursor.sequence else {
      throw SyncFault.historyChanged
    }
    let data = try Data(contentsOf: directory.appending(path: "\(sequence).json"))
    return try JSONDecoder().decode(Envelope.self, from: data)
  }

  func operationID(at sequence: Int) throws -> String {
    try envelope(at: sequence).id
  }

  func record(at sequence: Int) throws -> (String, SyncRevision) {
    let item = try envelope(at: sequence)
    return (item.id, try open(item))
  }

  private var prefix: Data {
    guard let epoch else { return Data() }
    return withUnsafeBytes(of: UInt32(epoch).bigEndian) { Data($0) }
  }

  private func seal(_ revision: SyncRevision) throws -> Envelope {
    guard revision.bytes.count <= 1_048_576 else { throw SyncFault.tooLarge }
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    // Escaping every slash can double the size of a base64-encoded binary part.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    let plain = try encoder.encode(revision)
    guard plain.count + 28 + prefix.count <= 1_048_576 else { throw SyncFault.tooLarge }
    let box = try AES.GCM.seal(plain, using: keys.last ?? key, authenticating: context(id))
    guard let data = box.combined else { throw SyncFault.invalidConfiguration }
    return Envelope(id: id, data: prefix + data)
  }

  func enqueue(_ revision: SyncRevision) throws {
    try persist(queue + [seal(revision)])
  }

  /// Snapshot uploads stage one part at a time. Never flush an abandoned
  /// preview's bytes when the user approves a different set of files.
  func stagePart(_ bytes: Data?) throws {
    guard !running, queue.count <= 1 else { throw SyncFault.busy }
    if let item = queue.first {
      let prior = try open(item)
      guard prior.path == ":part" else { throw SyncFault.invalidResponse }
      // Reuse the operation ID only within the current key generation.
      if prior.bytes == bytes && item.data.starts(with: prefix) { return }
    }
    if let bytes {
      try persist([seal(SyncRevision(fileID: UUID(), path: ":part", bytes: bytes))])
    } else if !queue.isEmpty {
      try persist([])
    }
  }

  /// Only the final manifest pointer publishes the previously uploaded chunks.
  func publish(_ revision: SyncRevision, checkpoint: String? = nil) async throws {
    guard !running, queue.isEmpty else { throw SyncFault.busy }
    let entry = try seal(revision)
    running = true
    defer { running = false }
    let (reply, response) = try await request(
      "ops/" + entry.id, sending: entry.data, conditional: true, checkpoint: checkpoint)
    guard response.statusCode == 200,
      Int(String(decoding: reply, as: UTF8.self)) == cursor.sequence + 1
    else { throw SyncFault.invalidResponse }

  }

  private func request(
    _ path: String, sending data: Data? = nil, conditional: Bool = false, checkpoint: String? = nil
  )
    async throws -> (
      Data, HTTPURLResponse
    )
  {
    var request = URLRequest(
      url: base.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData,
      timeoutInterval: 10)
    if let epoch {
      request.setValue("folder", forHTTPHeaderField: "X-Cairn-Scope")
      request.setValue(String(epoch), forHTTPHeaderField: "X-Cairn-Epoch")
    }
    request.httpMethod = data == nil ? "GET" : "PUT"
    request.setValue("1", forHTTPHeaderField: "X-Cairn-Retention")
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    if data != nil && cursor.sequence > 0 {
      request.setValue(cursor.id, forHTTPHeaderField: "X-Cairn-After")
    }
    if let checkpoint { request.setValue(checkpoint, forHTTPHeaderField: "X-Cairn-Checkpoint") }
    if conditional { request.setValue(cursor.id, forHTTPHeaderField: "X-Cairn-Expected") }
    request.httpBody = data
    let (body, response) = try await session.data(for: request, delegate: NoRedirect())
    guard let http = response as? HTTPURLResponse else { throw SyncFault.invalidResponse }
    guard http.statusCode == 200 || http.statusCode == 204 else {
      if http.statusCode == 409 { throw SyncFault.historyChanged }
      throw SyncFault.http(http.statusCode)
    }
    return (body, http)
  }

  /// Send at most the batch present at entry. New edits can queue during network waits.
  func push() async throws {
    guard !running else { throw SyncFault.busy }
    running = true
    defer { running = false }
    for item in queue {
      // Never publish a damaged queue entry or a revision sealed with a different key.
      _ = try open(item)
      let (reply, response) = try await request("ops/" + item.id, sending: item.data)
      guard response.statusCode == 200, let seq = Int(String(decoding: reply, as: UTF8.self)),
        seq > 0
      else { throw SyncFault.invalidResponse }
      try persist(Array(queue.dropFirst()))
    }
  }

  /// Capture ciphertext before advancing. Replay of the same sequence is safe after a crash.
  @discardableResult func pullOne() async throws -> SyncRevision? {
    guard !running else { throw SyncFault.busy }
    running = true
    defer { running = false }
    let (data, response) = try await request("next/" + cursor.id)
    supportsRetention = response.value(forHTTPHeaderField: "X-Cairn-Retention") == "1"
    if let role = response.value(forHTTPHeaderField: "X-Cairn-Role") {
      guard let current = Access(rawValue: role) else { throw SyncFault.invalidResponse }
      access = current
    } else {
      // Phase 2 servers omit the role header. Only private pairings can use them.
      guard epoch == nil else { throw SyncFault.invalidResponse }
      access = nil
    }
    if response.statusCode == 204 { return nil }
    guard let id = response.value(forHTTPHeaderField: "x-cairn-id"), id.utf8.count == 32,
      let number = response.value(forHTTPHeaderField: "x-cairn-sequence"),
      let sequence = Int(number), sequence > 0, sequence < Int.max,
      sequence == cursor.sequence + 1
        || (cursor.sequence == 0 && cursor.id == "start"
          && response.value(forHTTPHeaderField: "X-Cairn-Base") == number)
    else { throw SyncFault.invalidResponse }
    let envelope = Envelope(id: id, data: data)
    let revision = try open(envelope)
    let file = directory.appending(path: "\(sequence).json")
    if FileManager.default.fileExists(atPath: file.path) {
      guard try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: file)) == envelope
      else { throw SyncFault.historyChanged }
    } else {
      try JSONEncoder().encode(envelope).write(to: file, options: stateWrite)
    }
    let next = Cursor(
      id: id, sequence: sequence, first: cursor.sequence == 0 ? sequence : cursor.first)
    try JSONEncoder().encode(next).write(
      to: directory.appending(path: "cursor.json"), options: stateWrite)
    cursor = next
    return revision
  }

  func revision(at sequence: Int) throws -> SyncRevision {
    try record(at: sequence).1
  }
}

/// Matches `VaultDisk.privateWrite`, repeated because this file is also built
/// on its own: protected while locked on iOS, FileVault on macOS.
#if os(iOS)
  private let stateWrite: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]
#else
  private let stateWrite: Data.WritingOptions = [.atomic]
#endif
