import CryptoKit
import Foundation

private struct LiveCheckpoint: Codable {
  let received: Int
  let confirmed: Data
  let working: Data
  let diskHash: Data?
  var baseline: UUID? = nil
  var repair: Bool? = nil
}

struct LivePage: Codable {
  let first: Int?
  let head: Int
  let ops: [String]
  let presence: [String]
}

private struct LiveAppend: Encodable {
  var checkpoint: Bool? = nil
  let expected: Int
  let id: String
  let data: String
}

private struct LivePosition: Codable {
  let peer: String
  let name: String
  let anchor: Data
  let end: Data?
}

struct LivePeer: Equatable, Sendable {
  let id: String
  let name: String
  /// Start of the peer's selection, in UTF-16 units. The caret is drawn here.
  let offset: Int
  /// UTF-16 units selected from `offset`; zero for a bare caret.
  let length: Int

  init(id: String, name: String, offset: Int, length: Int = 0) {
    self.id = id
    self.name = name
    self.offset = offset
    self.length = length
  }
}

/// The relay orders encrypted deltas. Concurrent writes are merged against
/// the local replica, including keystrokes typed during a network request.
@MainActor final class LiveSync {
  private let writer = LiveWriter()
  private let fileID: UUID
  private let version: UUID
  private let installed: Data
  private var needsFullUpdate: Bool
  /// A checkpoint left out content this device holds. Publish it again even
  /// when the visible text already matches.
  private var repair = false
  /// What the server is known to hold while a repair is pending. Nil after a
  /// restart, when the repair sends the whole document instead.
  private var served: Replica?
  private let pair: SyncPair
  private let key: SymmetricKey
  private let epoch: Int?
  private let room: String
  private let cache: URL
  private let peer: String
  private let name: String
  private let session = URLSession(configuration: .ephemeral)
  private var received = 0
  private var lastDiskHash: Data?
  private let wire = LiveWire()
  var streaming: Bool { wire.connected }
  private var refreshAt = ContinuousClock.now
  private var lastCaret: NSRange?
  private var lastPositions: [String] = []
  private var lastCursors: [LivePeer] = []
  private var confirmed: Replica
  private var working: Replica
  private var positions: [String] = []
  private var announced: Data?
  private var heartbeat = ContinuousClock.now
  let viewer: Bool

  init(
    pair: SyncPair, report: Membership? = nil, privateAccess: PrivateSync.Access? = nil,
    version: UUID, file: SyncRevision, state: URL,
    name: String, sessionID: UUID = UUID()
  ) throws {
    try pair.validate()
    guard let text = String(data: file.bytes, encoding: .utf8) else { throw SyncFault.invalidConfiguration }
    if pair.folderOnly == true {
      guard let report, let secret = try pair.keys(report).last else { throw SyncFault.invalidConfiguration }
      viewer = report.role != "editor" && report.role != "owner"
      epoch = report.epoch
      key = SymmetricKey(data: secret)
    } else {
      guard report == nil, let privateAccess else { throw SyncFault.invalidConfiguration }
      viewer = privateAccess == .viewer
      epoch = nil
      key = LiveHistory.privateKey(pair)
    }
    self.peer = sessionID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    self.pair = pair
    self.fileID = file.fileID
    self.version = version
    installed = file.bytes
    needsFullUpdate = file.document != nil
    self.name = String(name.prefix(32))
    room = LiveHistory.room(share: pair.share, key: key, file: file, version: version)
    cache = state.appending(path: "live-" + room)
    confirmed = try LiveHistory.replica(file, text: text)
    working = confirmed
    // Keep item IDs across a lost acknowledgement, navigation or app restart.
    if FileManager.default.fileExists(atPath: cache.path) {
      let stored = try AES.GCM.SealedBox(combined: Data(contentsOf: cache))
      let data = try AES.GCM.open(stored, using: key, authenticating: aad("cache"))
      let checkpoint = try JSONDecoder().decode(LiveCheckpoint.self, from: data)
      confirmed = try merge(state: confirmed.bytes, remote: checkpoint.confirmed)
      working = try merge(state: confirmed.bytes, remote: checkpoint.working)
      received = checkpoint.received
      repair = checkpoint.repair == true
      if checkpoint.baseline == nil || checkpoint.baseline == version { lastDiskHash = checkpoint.diskHash }
    }
  }

  deinit { session.invalidateAndCancel() }

  private func aad(_ purpose: String) -> Data {
    Data("cairn/live/v1/\(pair.share)/\(room)/\(purpose)".utf8)
  }

  private func seal(_ bytes: Data, _ purpose: String) throws -> Data {
    guard let data = try AES.GCM.seal(bytes, using: key, authenticating: aad(purpose)).combined
    else { throw SyncFault.invalidResponse }
    return data
  }

  private func open(_ value: String, _ purpose: String) throws -> Data {
    guard let data = Data(base64Encoded: value) else { throw SyncFault.invalidResponse }
    return try AES.GCM.open(
      AES.GCM.SealedBox(combined: data), using: key,
      authenticating: aad(purpose))
  }

  private func request(_ url: URL, body: Data? = nil, json: Bool = false, method: String = "PUT")
    async throws -> Data
  {
    try Task.checkCancellation()
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
    request.httpMethod = body == nil ? "GET" : method
    request.httpBody = body
    request.setValue("Bearer " + pair.token, forHTTPHeaderField: "Authorization")
    if let epoch {
      request.setValue("folder", forHTTPHeaderField: "X-Cairn-Scope")
      request.setValue(String(epoch), forHTTPHeaderField: "X-Cairn-Epoch")
    }
    if json { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    request.setValue("1", forHTTPHeaderField: "X-Cairn-Retention")
    request.setValue("2", forHTTPHeaderField: "X-Cairn-Live")
    let (data, response) = try await session.data(for: request, delegate: NoRedirect())
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse else { throw SyncFault.invalidResponse }
    guard (200..<300).contains(http.statusCode) else { throw SyncFault.http(http.statusCode) }
    if let role = http.value(forHTTPHeaderField: "X-Cairn-Role"),
      (role == "viewer") != viewer
    {
      throw SyncFault.historyChanged
    }
    return data
  }

  private var endpoint: URL { pair.server.appending(path: "v1/shares/\(pair.share)/live/\(room)") }

  private func exchange(_ command: LiveWire.Command) async throws -> LiveWire.Reply? {
    var parts = URLComponents(url: endpoint.appending(path: "socket"), resolvingAgainstBaseURL: false)
    parts?.scheme = pair.server.scheme == "https" ? "wss" : "ws"
    guard let url = parts?.url else { throw SyncFault.invalidConfiguration }
    var request = URLRequest(url: url, timeoutInterval: 8)
    request.setValue("Bearer " + pair.token, forHTTPHeaderField: "Authorization")
    if let epoch {
      request.setValue("folder", forHTTPHeaderField: "X-Cairn-Scope")
      request.setValue(String(epoch), forHTTPHeaderField: "X-Cairn-Epoch")
    }
    request.setValue("2", forHTTPHeaderField: "X-Cairn-Live")
    request.setValue("1", forHTTPHeaderField: "X-Cairn-Retention")
    let response: LiveWire.Reply?
    do { response = try await wire.send(command, request: request) }
    catch is URLError {
      try Task.checkCancellation()
      return nil // Replay the identical append ID over HTTP after a lost reply.
    }
    try Task.checkCancellation()
    guard let response, let status = response.status else { return nil }
    guard (200..<300).contains(status) else { throw SyncFault.http(status) }
    guard (response.role == "viewer") == viewer else { throw SyncFault.historyChanged }
    return response
  }

  func pull(ifNeeded: Bool = false) async throws {
    if ifNeeded && !wire.dirty && .now < refreshAt { return }
    refreshAt = .now.advanced(by: .seconds(3))
    repeat {
      let url = endpoint.appending(queryItems: [
        URLQueryItem(name: "after", value: String(received))
      ])
      let page: LivePage
      if let reply = try await exchange(.init(action: "pull", after: received)) {
        guard let body = reply.data else { throw SyncFault.invalidResponse }
        page = body
      } else {
        page = try JSONDecoder().decode(LivePage.self, from: await request(url))
      }
      if let first = page.first {
        guard first > received, first <= page.head, !page.ops.isEmpty else { throw SyncFault.historyChanged }
        // Authenticate the checkpoint at its absolute sequence before moving
        // the cursor. Local, unacknowledged items stay in the working replica.
        let adopted = try LiveHistory.adopt(
          checkpoint: try? open(page.ops[0], "op/\(first)"), confirmed: confirmed)
        confirmed = adopted.confirmed
        // A checkpoint that covers everything confirmed here also covers
        // whatever an earlier one had dropped.
        repair = adopted.served != nil
        served = adopted.served
        received = first
      }
      let tail = page.ops.dropFirst(page.first == nil ? 0 : 1)
      guard page.head >= received + tail.count, page.head == received || !tail.isEmpty
      else { throw SyncFault.historyChanged }
      for value in tail {
        let delta = try open(value, "op/\(received + 1)")
        confirmed = try merge(state: confirmed.bytes, remote: delta)
        if let known = served { served = try merge(state: known.bytes, remote: delta) }
        received += 1
      }
      positions = page.presence
      if received == page.head { return }
    } while true
  }

  private var integrated = -1

  /// Whether `bytes` are the snapshot this session started from.
  func isInstalled(_ bytes: Data) -> Bool { bytes == installed }

  func reconcile(_ text: String, selection: NSRange, disk: Data? = nil) throws -> (String, NSRange)
  {
    // An interruption between receiving an edit and autosave can leave the
    // previous disk image in place. Never publish that as an inverse edit.
    let recovering =
      integrated < 0 && (installed.elementsEqual(text.utf8)
        || lastDiskHash == Data(SHA256.hash(data: Data(text.utf8))))
    let changed = !recovering && !working.body.utf8.elementsEqual(text.utf8)
    guard changed || integrated != received else { return (text, selection) }
    if viewer && changed { throw NoteError.changed }
    let local = changed ? try writer.write(state: working.bytes, body: text) : working
    let result =
      integrated == received ? local : try merge(state: local.bytes, remote: confirmed.bytes)
    func remap(_ offset: Int) throws -> Int {
      if recovering { return min(offset, result.body.utf16.count) }
      let anchor = try liveAnchor(state: local.bytes, offset: UInt32(min(offset, text.utf16.count)))
      return Int(try liveOffset(state: result.bytes, anchor: anchor) ?? 0)
    }
    var range = selection
    if !result.body.utf8.elementsEqual(text.utf8) {
      let start = try remap(selection.location)
      range = NSRange(location: start, length: max(0, try remap(NSMaxRange(selection)) - start))
    }
    let checkpoint = LiveCheckpoint(
      received: received, confirmed: confirmed.bytes,
      working: result.bytes, diskHash: disk.map { Data(SHA256.hash(data: $0)) }, baseline: version,
      repair: repair ? true : nil)
    try seal(JSONEncoder().encode(checkpoint), "cache").write(to: cache, options: .atomic)
    lastCaret = nil
    lastPositions = []
    lastCursors = []
    working = result
    integrated = received
    return (result.body, range)
  }

  func publish(caret: Int, length: Int = 0) async throws {
    guard !viewer else { return }
    // `reconcile` has merged the confirmed replica into the working one
    // whenever `integrated == received`, so a repair then sends all of it.
    if (repair && integrated == received) || !working.body.utf8.elementsEqual(confirmed.body.utf8) {
      let compact = streaming && (received + 1).isMultiple(of: 128) && working.bytes.count <= 760 * 1024
      let delta: Data
      if compact || needsFullUpdate || (repair && served == nil) {
        delta = working.bytes
      } else {
        delta = try liveDelta(state: working.bytes, acknowledged: (served ?? confirmed).bytes)
      }
      let payload = try seal(delta, "op/\(received + 1)").base64EncodedString()
      guard payload.count <= 1024 * 1024 else { throw SyncFault.tooLarge }
      let append = LiveAppend(
        checkpoint: compact ? true : nil, expected: received, id: String(SyncPair.randomToken().prefix(32)), data: payload)
      let encoder = JSONEncoder()
      encoder.outputFormatting = .withoutEscapingSlashes
      let bytes = try encoder.encode(append)
      if try await exchange(.init(action: "append", body: String(decoding: bytes, as: UTF8.self))) == nil {
        _ = try await request(endpoint, body: bytes, json: true)
      }
      confirmed = working
      needsFullUpdate = false
      repair = false
      served = nil
      received += 1
      integrated = received
    }
    let range = NSRange(location: caret, length: length)
    guard lastCaret != range || .now >= heartbeat else { return }
    lastCaret = range
    let anchor = try liveAnchor(
      state: working.bytes, offset: UInt32(min(caret, working.body.utf16.count)))
    let end = length == 0 ? nil : try liveAnchor(
      state: working.bytes, offset: UInt32(min(NSMaxRange(range), working.body.utf16.count)))
    let signature = anchor + (end ?? Data())
    if signature != announced || .now >= heartbeat {
      let position = LivePosition(peer: peer, name: name, anchor: anchor, end: end)
      let body = try seal(JSONEncoder().encode(position), "presence").base64EncodedData()
      if try await exchange(.init(action: "presence", body: String(decoding: body, as: UTF8.self), peer: peer)) == nil {
        _ = try await request(endpoint.appending(path: "presence/\(peer)"), body: body)
      }
      announced = signature
      heartbeat = .now.advanced(by: .seconds(3))
    }
  }

  /// Only retire a room when the installed snapshot contains the exact
  /// acknowledged text. A racing append invalidates retirement on the server.
  func retireIfCovered(by plan: SyncPlan, share: String, snapshot: String) async throws {
    guard pair.share == share, !viewer, !repair, received > 0, integrated == received,
      plan.target != version, working.body.utf8.elementsEqual(confirmed.body.utf8),
      let file = plan.result.first(where: { $0.fileID == fileID }),
      file.document == nil, file.bytes.elementsEqual(confirmed.body.utf8)
    else { return }
    let body = try JSONSerialization.data(withJSONObject: ["head": received, "snapshot": snapshot])
    _ = try await request(
      endpoint.appending(path: "retire"), body: body, json: true, method: "POST")
  }

  func cursors() -> [LivePeer] {
    if lastPositions == positions { return lastCursors }
    lastPositions = positions
    var seen = Set<String>()
    lastCursors = positions.compactMap { value in
      guard
        let position = try? JSONDecoder().decode(LivePosition.self, from: open(value, "presence")),
        position.peer != peer, position.peer.utf8.count == 32,
        position.peer.utf8.allSatisfy({ "0123456789abcdef".utf8.contains($0) }),
        seen.insert(position.peer).inserted,
        let offset = try? liveOffset(state: working.bytes, anchor: position.anchor),
        offset <= working.body.utf16.count
      else { return nil }
      let end = position.end.flatMap { try? liveOffset(state: working.bytes, anchor: $0) } ?? offset
      guard end <= working.body.utf16.count else { return nil }
      return LivePeer(
        id: position.peer, name: String(position.name.filter { !$0.isNewline }.prefix(32)),
        offset: Int(min(offset, end)), length: abs(Int(end) - Int(offset)))
    }
    return lastCursors
  }
}

/// Snapshot publication and live editing must use the same item IDs. Replaying
/// a character diff for an edit already sent on the socket would duplicate it.
struct LiveHistory: Sendable {
  let share: String
  let key: SymmetricKey
  let state: URL
  let version: UUID

  static func privateKey(_ pair: SyncPair) -> SymmetricKey {
    HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: pair.key), salt: Data(pair.share.utf8),
      info: Data("cairn/private/live/v1".utf8), outputByteCount: 32)
  }

  static func room(share: String, key: SymmetricKey, file: SyncRevision, version: UUID) -> String {
    let lineage = file.document?.lineage ?? version
    let context = "cairn/live/v1/\(share)/\(lineage)/\(file.fileID)"
    return HMAC<SHA256>.authenticationCode(for: Data(context.utf8), using: key)
      .map { String(format: "%02x", $0) }.joined()
  }

  static func replica(_ file: SyncRevision, text: String) throws -> Replica {
    guard let document = file.document else { return liveSeed(body: text) }
    let value = try merge(state: liveSeed(body: "").bytes, remote: document.state)
    guard value.body.utf8.elementsEqual(file.bytes) else { throw SyncFault.historyChanged }
    return value
  }

  private func cache(for old: SyncRevision) -> (url: URL, aad: Data) {
    let room = Self.room(share: share, key: key, file: old, version: version)
    return (state.appending(path: "live-" + room), Data("cairn/live/v1/\(share)/\(room)/cache".utf8))
  }

  /// Text that only this device's co-editing checkpoint for `old` holds: live edits
  /// that never reached the file. When a note's co-editing history is not carried
  /// forward, the next session opens a different room and would never read this
  /// checkpoint again, so the planner keeps the text as a separate copy.
  func stranded(old: SyncRevision, remote: SyncRevision, local: Data) -> Data? {
    let cache = cache(for: old)
    guard let sealed = try? Data(contentsOf: cache.url),
      let box = try? AES.GCM.SealedBox(combined: sealed),
      let opened = try? AES.GCM.open(box, using: key, authenticating: cache.aad),
      let checkpoint = try? JSONDecoder().decode(LiveCheckpoint.self, from: opened)
    else { return nil }
    let base =
      (try? Self.replica(old, text: String(decoding: old.bytes, as: UTF8.self))) ?? liveSeed(body: "")
    guard let saved = try? merge(state: base.bytes, remote: checkpoint.working) else { return nil }
    let body = Data(saved.body.utf8)
    // Equal to the file as it was when the checkpoint was written: nothing unsaved.
    guard body != local, body != old.bytes, body != remote.bytes,
      checkpoint.diskHash != Data(SHA256.hash(data: body))
    else { return nil }
    return body
  }

  /// Writes the checkpoint a live session keeps for `old`. For tests.
  func storeCheckpoint(working: Replica, disk: Data?, for old: SyncRevision) throws {
    let cache = cache(for: old)
    let checkpoint = LiveCheckpoint(
      received: 0, confirmed: working.bytes, working: working.bytes,
      diskHash: disk.map { Data(SHA256.hash(data: $0)) }, baseline: version)
    let box = try AES.GCM.seal(
      JSONEncoder().encode(checkpoint), using: key, authenticating: cache.aad)
    guard let combined = box.combined else { throw SyncFault.invalidResponse }
    try combined.write(to: cache.url, options: .atomic)
  }

  /// A checkpoint replaces a room's history, and any editor may write one.
  /// The device always keeps what it had confirmed. When the checkpoint lacks
  /// some of that, `served` is what the server now holds, so the device can
  /// publish the difference again. An unreadable checkpoint counts as empty.
  static func adopt(checkpoint: Data?, confirmed: Replica) throws
    -> (confirmed: Replica, served: Replica?)
  {
    let empty = liveSeed(body: "")
    guard let view = checkpoint.flatMap({ try? merge(state: empty.bytes, remote: $0) }) else {
      return (confirmed, empty)
    }
    let kept = try merge(state: confirmed.bytes, remote: view.bytes)
    return (kept, try liveCovers(offered: view.bytes, state: confirmed.bytes) ? nil : view)
  }

  func combine(old: SyncRevision, remote: SyncRevision, path: String, local: Data) throws -> SyncRevision? {
    guard path.lowercased().hasSuffix(".md"), max(old.bytes.count, local.count, remote.bytes.count) <= 512 * 1024
    else { return nil }
    let lineage = old.document?.lineage ?? version
    if let next = remote.document {
      guard next.lineage == lineage else { return nil }
    } else if remote.bytes != old.bytes || old.document != nil {
      // A legacy client or an explicit restore started a new lineage.
      return nil
    }
    let cache = cache(for: old)
    let cached = FileManager.default.fileExists(atPath: cache.url.path)
    if !cached, local == old.bytes {
      guard remote.document != nil else { return nil }
      // Never adopt a state whose text differs from the published file.
      _ = try Self.replica(remote, text: "")
      var file = SyncRevision(fileID: old.fileID, path: path, bytes: remote.bytes)
      file.document = remote.document
      return file
    }
    guard let original = String(data: old.bytes, encoding: .utf8),
      let text = String(data: local, encoding: .utf8),
      let latest = String(data: remote.bytes, encoding: .utf8)
    else { return nil }
    let base = try Self.replica(old, text: original)
    var localReplica = base
    if cached {
      let box = try AES.GCM.SealedBox(combined: Data(contentsOf: cache.url))
      let checkpoint = try JSONDecoder().decode(LiveCheckpoint.self,
        from: AES.GCM.open(box, using: key, authenticating: cache.aad))
      let saved = try merge(state: base.bytes, remote: checkpoint.working)
      // A user may keep typing offline after saving a live edit. Diff from
      // the cached replica so the server and disk retain the same item IDs.
      // An unchanged pre-autosave disk image is not a new edit.
      let continued = checkpoint.baseline == version && local != old.bytes
        && checkpoint.diskHash != Data(SHA256.hash(data: local))
      if saved.body.utf8.elementsEqual(local) || continued { localReplica = saved }
    }
    if !localReplica.body.utf8.elementsEqual(local) {
      localReplica = try edit(state: localReplica.bytes, body: text, name: "")
    }
    let combined: Replica
    if remote.bytes == local && remote.document != nil {
      combined = try Self.replica(remote, text: latest)
    } else if remote.document != nil {
      combined = try merge(state: localReplica.bytes, remote: Self.replica(remote, text: latest).bytes)
    } else { combined = localReplica }
    return SyncRevision(fileID: old.fileID, path: path, bytes: Data(combined.body.utf8),
      document: SyncDocument(lineage: lineage, state: combined.bytes))
  }
}
