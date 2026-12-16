import Compression
import CryptoKit
import Foundation

struct InkEnvelope: Codable {
  let frame: InkPreviewFrame
  var saved: String?
}

/// Seal the entire frame before splitting it. AES-GCM authenticates the
/// reassembled bytes, including their order, length and session metadata.
struct InkCipher: Sendable {
  let room: String
  private let key: SymmetricKey
  private let context: Data
  static let limit = 4 * 1024 * 1024
  private static let decodedLimit = 24 * 1024 * 1024

  init(pair: SyncPair, version: UUID, file: UUID, base: String) throws {
    try pair.validate()
    guard pair.folderOnly != true, pair.invitation != true else {
      throw SyncFault.invalidConfiguration
    }
    context = Data("cairn/ink-preview/v1/\(pair.share)/\(version)/\(file)/\(base)".utf8)
    let secret = SymmetricKey(data: pair.key)
    room = HMAC<SHA256>.authenticationCode(for: context, using: secret)
      .map { String(format: "%02x", $0) }.joined()
    key = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: secret, salt: context,
      info: Data("ink-payload".utf8), outputByteCount: 32)
  }

  func seal(_ envelope: InkEnvelope) throws -> Data {
    let raw = try JSONEncoder().encode(envelope)
    guard raw.count <= Self.decodedLimit else { throw SyncFault.tooLarge }
    let compressed = try (raw as NSData).compressed(using: .zlib) as Data
    var payload = withUnsafeBytes(of: UInt32(raw.count).bigEndian) { Data($0) }
    payload.append(compressed)
    payload.append(Data(repeating: 0, count: (256 - payload.count % 256) % 256))
    guard let sealed = try AES.GCM.seal(payload, using: key, authenticating: context).combined,
      sealed.count <= Self.limit / 4 * 3
    else { throw SyncFault.tooLarge }
    return sealed.base64EncodedData()
  }

  func open(_ value: String) throws -> InkEnvelope {
    guard value.utf8.count <= Self.limit, let data = Data(base64Encoded: value) else {
      throw SyncFault.invalidResponse
    }
    let payload = try AES.GCM.open(
      AES.GCM.SealedBox(combined: data), using: key, authenticating: context)
    guard payload.count > 4 else { throw SyncFault.invalidResponse }
    let length = payload.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    guard (1...Self.decodedLimit).contains(length) else { throw SyncFault.tooLarge }
    var raw = Data(count: length + 1)
    let actual = raw.withUnsafeMutableBytes { dest in
      payload.withUnsafeBytes { src in
        guard let output = dest.bindMemory(to: UInt8.self).baseAddress,
          let input = src.bindMemory(to: UInt8.self).baseAddress
        else { return 0 }
        return compression_decode_buffer(
          output, length + 1, input + 4, payload.count - 4, nil, COMPRESSION_ZLIB)
      }
    }
    guard actual == length else { throw SyncFault.invalidResponse }
    return try JSONDecoder().decode(InkEnvelope.self, from: raw.prefix(length))
  }
}

extension UUID {
  var inkPeer: String { uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
}

@MainActor final class InkRelay {
  let cipher: InkCipher
  let viewer: Bool
  private let socket = LiveWire()
  private let endpoint: URL
  private let token: String
  private let session = URLSession(configuration: .ephemeral)
  private var check = ContinuousClock.now
  var streaming: Bool { socket.connected }

  init(pair: SyncPair, version: UUID, file: UUID, base: String, viewer: Bool) throws {
    self.viewer = viewer
    cipher = try InkCipher(pair: pair, version: version, file: file, base: base)
    endpoint = pair.server.appending(path: "v1/shares/\(pair.share)/live/\(cipher.room)")
    token = pair.token
  }

  deinit { session.invalidateAndCancel() }

  static func connect(_ entry: SavedPair, root: URL, path: String, base: String) async throws
    -> InkRelay
  {
    try entry.checkFolder(root)
    let engine = try VaultSync(
      root: root, scope: entry.folder, pair: entry.pair, keys: [],
      expectedIdentity: entry.folderIdentity)
    let name = entry.folder.isEmpty ? path : String(path.dropFirst(entry.folder.count + 1))
    guard let (version, file, _) = try await engine.liveBase(path: name),
      let access = await engine.liveAccess, VaultDisk.digest(file.bytes) == base
    else { throw SyncFault.historyChanged }
    return try InkRelay(
      pair: entry.pair, version: version, file: file.fileID, base: base, viewer: access == .viewer)
  }

  private func request(_ url: URL) -> URLRequest {
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    request.setValue("1", forHTTPHeaderField: "X-Cairn-Retention")
    return request
  }

  private func http(_ query: [String: String], body: Data? = nil) async throws -> Data {
    try Task.checkCancellation()
    var req = request(
      endpoint.appending(path: "ink").appending(
        queryItems: query.map { URLQueryItem(name: $0.key, value: $0.value) }))
    if let body {
      guard !viewer else { throw SyncFault.http(403) }
      req.httpMethod = "PUT"
      req.httpBody = body
    }
    let (data, response) = try await session.data(for: req, delegate: NoRedirect())
    try Task.checkCancellation()
    guard let response = response as? HTTPURLResponse else { throw SyncFault.invalidResponse }
    guard (200..<300).contains(response.statusCode) else {
      throw SyncFault.http(response.statusCode)
    }
    guard response.value(forHTTPHeaderField: "X-Cairn-Role") == (viewer ? "viewer" : "editor")
    else { throw SyncFault.historyChanged }
    return data
  }

  func signal(_ kind: String, peer: String) async throws {
    _ = try await http(
      ["kind": kind, "peer": peer, "seq": "0", "parts": "1", "part": "0"], body: Data())
  }

  func publish(_ envelope: InkEnvelope) async throws {
    let frame = envelope.frame
    let encoded = try await Task.detached(priority: .userInitiated) { [cipher] in
      try cipher.seal(envelope)
    }.value
    let size = 1024 * 1024
    let parts = (encoded.count + size - 1) / size
    let kind: String
    if case .cumulative = frame.payload { kind = "full" } else { kind = "delta" }
    for part in 0..<parts {
      _ = try await http(
        [
          "kind": kind, "peer": frame.session.inkPeer, "seq": String(frame.sequence),
          "part": String(part), "parts": String(parts),
        ], body: encoded.subdata(in: part * size..<min(encoded.count, (part + 1) * size)))
    }
  }

  func pull(peer: String, after: Int, force: Bool = false) async throws -> LivePage? {
    if !force && (!socket.connected || !socket.dirty) && .now < check { return nil }
    var url = URLComponents(url: endpoint.appending(path: "socket"), resolvingAgainstBaseURL: false)
    url?.scheme = endpoint.scheme == "https" ? "wss" : "ws"
    guard let url = url?.url else { throw SyncFault.invalidConfiguration }
    do {
      if let reply = try await socket.send(
        .init(action: "ink", after: after, peer: peer), request: request(url)),
        reply.status == 200, reply.role == (viewer ? "viewer" : "editor"), let page = reply.data
      {
        check = .now.advanced(by: .seconds(2))
        return page
      }
    } catch is URLError { try Task.checkCancellation() }
    check = .now.advanced(by: .milliseconds(350))
    return try await poll(peer: peer, after: after)
  }

  func poll(peer: String, after: Int) async throws -> LivePage {
    let bytes = try await http(["peer": peer, "after": String(after)])
    return try JSONDecoder().decode(LivePage.self, from: bytes)
  }
}

extension SavedPair {
  @MainActor static func inkConnection(_ root: URL, _ path: String, forCoediting: Bool = false) throws -> SavedPair? {
    try read(root).first {
      $0.live == true && (forCoediting || $0.inkPreview == true) && $0.pendingToken == nil
        && $0.pair.folderOnly != true && $0.pair.invitation != true
        && ($0.folder.isEmpty || path.hasPrefix($0.folder + "/"))
    }
  }
}

/// Publication is independent of the checkpoint queue. Closing the editor
/// cancels outstanding uploads before sending a best-effort terminal message.
@MainActor final class InkPublisher {
  private let channel: InkPreviewChannel
  private var worker: Task<Void, Never>?
  private var relay: InkRelay?
  private var last: InkPreviewFrame?
  private let generation = SavedPair.generation

  init(channel: InkPreviewChannel) { self.channel = channel }

  func start(
    entry: SavedPair, root: URL, path: String, base: String,
    status: @escaping @MainActor (String) -> Void
  ) {
    worker = Task { [weak self] in
      guard let self else { return }
      do {
        let connection = try await InkRelay.connect(entry, root: root, path: path, base: base)
        try Task.checkCancellation()
        guard !connection.viewer else { throw SyncFault.http(403) }
        relay = connection
        let heartbeat = Task { [weak self] in
          while !Task.isCancelled {
            try await Task.sleep(for: .seconds(3))
            guard let self else { return }
            guard self.generation == SavedPair.generation else {
              self.stop()
              return
            }
            do {
              try await connection.signal("ping", peer: self.channel.id.inkPeer)
            } catch SyncFault.http(409) { self.channel.refresh() } catch is URLError {
              status("Preview reconnecting…")
              self.channel.refresh()
            } catch {
              status("Preview paused")
              self.stop()
              return
            }
          }
        }
        defer { heartbeat.cancel() }
        for await frame in channel.frames {
          try Task.checkCancellation()
          guard generation == SavedPair.generation else { throw SyncFault.historyChanged }
          if case .end = frame.payload { break }
          do {
            try await connection.publish(InkEnvelope(frame: frame))
            last = frame
            status("Sharing unsaved ink")
          } catch SyncFault.http(409) {
            channel.refresh()
          } catch SyncFault.http(413), SyncFault.tooLarge {
            guard case .delta = frame.payload else { throw SyncFault.tooLarge }
            channel.refresh()
          } catch is URLError {
            status("Preview reconnecting…")
            try await Task.sleep(for: .seconds(1))
            channel.refresh()
          }
        }
        try Task.checkCancellation()
        status("Save to update other devices")
      } catch {
        guard !Task.isCancelled else { return }
        status("Preview paused · Save to sync")
      }
      stop()
    }
  }

  func stop(saved: String? = nil) {
    channel.finish()
    worker?.cancel()
    worker = nil
    guard let relay else { return }
    self.relay = nil
    let peer = channel.id.inkPeer
    Task { [last] in
      if let saved, let last {
        let end = InkPreviewFrame(
          session: last.session, base: last.base,
          sequence: last.sequence + 1, payload: .end)
        do {
          try await relay.publish(InkEnvelope(frame: end, saved: saved))
          return
        } catch {}
      }
      try? await relay.signal("end", peer: peer)
    }
  }
}

struct InkReception {
  var peer = ""
  var after = 0
  var projection: InkPreviewProjection?
  var saved: String?

  mutating func accept(_ page: LivePage, cipher: InkCipher, bytes: Data) throws {
    guard page.presence.count == 1, let active = page.presence.first else {
      self = Self()
      return
    }
    if active != peer { self = Self() }
    guard let first = page.first, page.head >= 0, page.head <= Int(Int32.max), page.ops.count <= 256,
      first == page.head + 1 - page.ops.count
    else { throw SyncFault.invalidResponse }
    let base = VaultDisk.digest(bytes)
    for (index, value) in page.ops.enumerated() {
      let message = try cipher.open(value)
      let frame = message.frame
      guard frame.session.inkPeer == active, frame.sequence == first + index,
        frame.sequence > after
      else { throw SyncFault.invalidResponse }
      if projection == nil {
        projection = try InkPreviewProjection(session: frame.session, bytes: bytes)
        peer = active
      }
      guard frame.base == base else { throw SyncFault.historyChanged }
      if case .end = frame.payload, let digest = message.saved {
        saved = digest
      } else {
        try projection?.receive(frame)
      }
      after = frame.sequence
    }
  }
}
