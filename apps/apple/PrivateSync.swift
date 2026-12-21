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
  private(set) var supportsPartBatches = false
  private let keys: [SymmetricKey]
  private var epoch: Int? { keys.indices.last }
  private struct Envelope: Codable, Equatable {
    let id: String
    let data: Data

    static let idLength = 32
    static let sizeRange = 28...1_048_576

    static func validID(_ id: String) -> Bool {
      id.utf8.count == idLength && id.utf8.allSatisfy { "0123456789abcdef".utf8.contains($0) }
    }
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
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    try encoder.encode(next).write(
      to: directory.appending(path: "outbox.json"), options: stateWrite)
    queue = next
  }

  var pending: Int { queue.count }
  var received: Int { cursor.sequence }
  var firstSequence: Int { cursor.first ?? 1 }
  var headID: String { cursor.id }

  // This is a disposable local cache. Bind it to the full cursor and current
  // key generation so rollback, pruning or rotation forces a rebuild.
  private var indexURL: URL { directory.appending(path: "archive-index.bin") }
  private var indexContext: Data {
    Data("cairn/index/v1/\(share)/\(epoch ?? -1)/\(firstSequence)/\(cursor.sequence)/\(cursor.id)".utf8)
  }

  func loadIndex(at sequence: Int) -> Data? {
    guard cursor.sequence == sequence,
      let data = try? Data(contentsOf: indexURL),
      let box = try? AES.GCM.SealedBox(combined: data)
    else { return nil }
    return try? AES.GCM.open(box, using: keys.last ?? key, authenticating: indexContext)
  }

  func saveIndex(_ data: Data, at sequence: Int) {
    guard cursor.sequence == sequence,
      let box = try? AES.GCM.seal(data, using: keys.last ?? key, authenticating: indexContext)
    else { return }
    try? box.combined?.write(to: indexURL, options: stateWrite)
  }

  /// On disk the fixed-width operation ID precedes the original ciphertext.
  /// Read older JSON records in place, including replays after a failed cursor write.
  private func storedEnvelope(at sequence: Int) throws -> Envelope? {
    let binary = directory.appending(path: "\(sequence).bin")
    let legacy = directory.appending(path: "\(sequence).json")
    let fm = FileManager.default
    if fm.fileExists(atPath: binary.path) {
      guard !fm.fileExists(atPath: legacy.path) else { throw SyncFault.historyChanged }
      let bytes = try Data(contentsOf: binary)
      let id = String(decoding: bytes.prefix(Envelope.idLength), as: UTF8.self)
      guard Envelope.validID(id), Envelope.sizeRange.contains(bytes.count - Envelope.idLength)
      else { throw SyncFault.invalidResponse }
      return Envelope(id: id, data: Data(bytes.dropFirst(Envelope.idLength)))
    }
    guard fm.fileExists(atPath: legacy.path) else { return nil }
    return try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: legacy))
  }

  private func envelope(at sequence: Int) throws -> Envelope {
    guard sequence >= firstSequence, sequence <= cursor.sequence,
      let item = try storedEnvelope(at: sequence)
    else { throw SyncFault.historyChanged }
    return item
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

  func stagePart(_ bytes: Data?) throws {
    try stageParts(bytes.map { [$0] } ?? [])
  }

  /// Reuse IDs only when the entire approved batch and key generation match.
  /// Never publish any leftover parts from an abandoned preview.
  private func stageParts(_ parts: [Data]) throws {
    guard !running else { throw SyncFault.busy }
    var matches = queue.count == parts.count
    for (offset, item) in queue.enumerated() {
      let prior = try open(item)
      guard prior.path == ":part" else { throw SyncFault.invalidResponse }
      if matches && (prior.bytes != parts[offset] || !item.data.starts(with: prefix)) {
        matches = false
      }
    }
    if matches { return }
    try persist(parts.map { try seal(SyncRevision(fileID: UUID(), path: ":part", bytes: $0)) })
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
    // The server accepted exactly these bytes as the next record, so log
    // them now rather than downloading our own record again.
    try capture([entry], startingAt: cursor.sequence + 1)
  }

  private func request(
    _ path: String, sending data: Data? = nil, conditional: Bool = false, checkpoint: String? = nil,
    batch: Bool = false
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
    if batch { request.setValue("1", forHTTPHeaderField: "X-Cairn-Batch") }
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

  private func send(_ item: Envelope) async throws -> Int {
    let (reply, response) = try await request("ops/" + item.id, sending: item.data)
    guard response.statusCode == 200, let seq = Int(String(decoding: reply, as: UTF8.self)),
      seq > 0, seq < Int.max
    else { throw SyncFault.invalidResponse }
    return seq
  }

  /// A batch is committed as a contiguous run. If a writer got there
  /// first, pull the gap and our operations in log order instead.
  func pushParts(_ parts: [Data]) async throws -> (first: Int, ids: [String])? {
    guard (1...64).contains(parts.count), parts.count == 1 || supportsPartBatches else {
      throw SyncFault.invalidConfiguration
    }
    try stageParts(parts)
    let items = queue
    running = true
    defer { running = false }
    let first: Int
    if items.count == 1, let item = items.first {
      first = try await send(item)
    } else {
      var body = Data()
      for item in items {
        body.append(contentsOf: item.id.utf8)
        withUnsafeBytes(of: UInt32(item.data.count).bigEndian) { body.append(contentsOf: $0) }
        body.append(item.data)
      }
      guard body.count <= 1792 * 1024 else { throw SyncFault.tooLarge }
      let (reply, response) = try await request("parts", sending: body)
      guard response.statusCode == 200, let number = Int(String(decoding: reply, as: UTF8.self)),
        number > 0, number <= Int.max - items.count
      else { throw SyncFault.invalidResponse }
      first = number
    }
    let contiguous = first == cursor.sequence + 1
    if contiguous {
      try capture(items, startingAt: first)
    }
    try persist(Array(queue.dropFirst(items.count)))
    return contiguous ? (first, items.map(\.id)) : nil
  }

  /// Send at most the batch present at entry. New edits can queue during network waits.
  func push() async throws {
    guard !running else { throw SyncFault.busy }
    running = true
    defer { running = false }
    for item in queue {
      // Never publish a damaged queue entry or a revision sealed with a different key.
      _ = try open(item)
      _ = try await send(item)
      try persist(Array(queue.dropFirst()))
    }
  }

  @discardableResult func pullOne() async throws -> SyncRevision? {
    try await pullRecords(batch: false).first?.revision
  }

  typealias Record = (id: String, sequence: Int, revision: SyncRevision)

  func pullRecords(batch: Bool = true) async throws -> [Record] {
    guard !running else { throw SyncFault.busy }
    running = true
    defer { running = false }
    let (data, response) = try await request("next/" + cursor.id, batch: batch)
    supportsPartBatches = response.value(forHTTPHeaderField: "X-Cairn-Upload-Batch") == "1"
    supportsRetention = response.value(forHTTPHeaderField: "X-Cairn-Retention") == "1"
    if let role = response.value(forHTTPHeaderField: "X-Cairn-Role") {
      guard let current = Access(rawValue: role) else { throw SyncFault.invalidResponse }
      access = current
    } else {
      // Phase 2 servers omit the role header. Only private pairings can use them.
      guard epoch == nil else { throw SyncFault.invalidResponse }
      access = nil
    }
    if response.statusCode == 204 { return [] }
    let base = response.value(forHTTPHeaderField: "X-Cairn-Base")
    if let format = response.value(forHTTPHeaderField: "X-Cairn-Batch") {
      guard batch, format == "1" else { throw SyncFault.invalidResponse }
      return try captureBatch(data, base: base)
    }
    // Older servers ignore the opt-in header and return one raw envelope.
    guard let id = response.value(forHTTPHeaderField: "x-cairn-id"), id.utf8.count == 32,
      let number = response.value(forHTTPHeaderField: "x-cairn-sequence"),
      let sequence = Int(number), sequence > 0, sequence < Int.max,
      sequence == cursor.sequence + 1
        || (cursor.sequence == 0 && cursor.id == "start" && base == number)
    else { throw SyncFault.invalidResponse }
    let envelope = Envelope(id: id, data: data)
    let revision = try open(envelope)
    try capture([envelope], startingAt: sequence)
    return [(id, sequence, revision)]
  }

  /// Each frame contains a 32-byte operation ID, big-endian u64 sequence,
  /// big-endian u32 length and one independently authenticated envelope.
  private func captureBatch(_ data: Data, base: String?) throws -> [Record] {
    guard !data.isEmpty, data.count <= 2 * 1024 * 1024 else { throw SyncFault.invalidResponse }
    var remaining = data[...]
    var records: [Record] = []
    var envelopes: [Envelope] = []
    var previous = cursor.sequence
    while !remaining.isEmpty {
      try Task.checkCancellation()
      guard records.count < 64, remaining.count >= 44 else { throw SyncFault.invalidResponse }
      let id = String(decoding: remaining.prefix(32), as: UTF8.self)
      let number = remaining.dropFirst(32).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
      let length = remaining.dropFirst(40).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
      remaining = remaining.dropFirst(44)
      guard Envelope.validID(id),
        let sequence = Int(exactly: number), sequence > 0, sequence < Int.max,
        sequence == previous + 1 || (previous == 0 && cursor.id == "start" && base == String(sequence)),
        Envelope.sizeRange.contains(length), length <= remaining.count
      else { throw SyncFault.invalidResponse }
      let envelope = Envelope(id: id, data: Data(remaining.prefix(length)))
      records.append((id, sequence, try open(envelope)))
      envelopes.append(envelope)
      previous = sequence
      remaining = remaining.dropFirst(length)
    }
    guard let first = records.first else { throw SyncFault.invalidResponse }
    try capture(envelopes, startingAt: first.sequence)
    return records
  }

  /// Commit the cursor only after all ciphertext is on disk. If interrupted,
  /// the next request replays the page and checks every already-written record.
  private func capture(_ items: [Envelope], startingAt first: Int) throws {
    guard let last = items.last else { throw SyncFault.invalidResponse }
    for (offset, item) in items.enumerated() {
      try Task.checkCancellation()
      let sequence = first + offset
      if let stored = try storedEnvelope(at: sequence) {
        guard stored == item else { throw SyncFault.historyChanged }
      } else {
        guard Envelope.validID(item.id), Envelope.sizeRange.contains(item.data.count)
        else { throw SyncFault.invalidResponse }
        var bytes = Data(item.id.utf8)
        bytes.append(item.data)
        try bytes.write(to: directory.appending(path: "\(sequence).bin"), options: stateWrite)
      }
    }
    let next = Cursor(
      id: last.id, sequence: first + (items.count - 1),
      first: cursor.sequence == 0 ? first : cursor.first)
    try JSONEncoder().encode(next).write(
      to: directory.appending(path: "cursor.json"), options: stateWrite)
    cursor = next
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
