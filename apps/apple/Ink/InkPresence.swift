import CryptoKit
import PencilKit
import SwiftUI

/// A finished stroke that has not reached the durable drawing yet. Peers draw
/// it until the commit containing its ID lands, so ink never blinks out
/// between the live trail and the shared file. Points are absolute page
/// coordinates in 1/8 pt: one Int32 pair, then Int16 deltas, big-endian.
struct InkStrokePreview: Codable, Equatable {
  static let maxPoints = 192
  private static let unit = 8.0

  let id: String
  let page: String
  let marker: Bool
  let rgba: [UInt8]
  let width: Double
  let points: Data
}

extension InkStrokePreview {
  init?(_ stroke: InkDocument.Stroke, page: String) {
    guard stroke.rgba.count == 4, let pencil = try? stroke.pencilStroke() else { return nil }
    let t = pencil.transform
    let control = pencil.path.map(\.location)
    let length = zip(control, control.dropFirst()).reduce(0.0) {
      $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y)
    }
    var samples = Array(
      pencil.path.interpolatedPoints(by: .distance(max(1, length / Double(Self.maxPoints - 2)))))
    if samples.isEmpty { samples = Array(pencil.path) }
    if samples.count > Self.maxPoints {
      let step = Double(samples.count - 1) / Double(Self.maxPoints - 1)
      samples = (0..<Self.maxPoints).map { samples[Int((Double($0) * step).rounded())] }
    }
    let widths = samples.map(\.size.width).sorted()
    guard let median = widths.isEmpty ? nil : widths[widths.count / 2] else { return nil }
    let scale = sqrt(abs(t.a * t.d - t.b * t.c))
    self.init(
      id: stroke.id, page: page, marker: stroke.tool == .marker,
      rgba: stroke.rgba.map { UInt8((min(1, max(0, $0)) * 255).rounded()) },
      width: min(128, max(0.25, ((median * scale) * 4).rounded() / 4)),
      points: Self.encode(samples.map { $0.location.applying(t) }))
  }

  static func encode(_ points: [CGPoint]) -> Data {
    var data = Data()
    var last: (Int, Int)?
    for point in points {
      guard point.x.isFinite, point.y.isFinite, abs(point.x) < 1e7, abs(point.y) < 1e7 else {
        continue
      }
      let q = (Int((point.x * unit).rounded()), Int((point.y * unit).rounded()))
      if let l = last {
        guard q != l, let dx = Int16(exactly: q.0 - l.0), let dy = Int16(exactly: q.1 - l.1)
        else { continue }
        withUnsafeBytes(of: dx.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: dy.bigEndian) { data.append(contentsOf: $0) }
      } else {
        withUnsafeBytes(of: Int32(q.0).bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: Int32(q.1).bigEndian) { data.append(contentsOf: $0) }
      }
      last = q
    }
    return data
  }

  func decoded() -> [CGPoint]? {
    let b = [UInt8](points)
    guard b.count >= 8, (b.count - 8) % 4 == 0, b.count <= 8 + 4 * (Self.maxPoints - 1) else {
      return nil
    }
    func int32(_ i: Int) -> Int {
      Int(Int32(bitPattern: UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8
        | UInt32(b[i + 3])))
    }
    func int16(_ i: Int) -> Int { Int(Int16(bitPattern: UInt16(b[i]) << 8 | UInt16(b[i + 1]))) }
    var x = int32(0)
    var y = int32(4)
    var result = [CGPoint(x: Double(x) / Self.unit, y: Double(y) / Self.unit)]
    for i in stride(from: 8, to: b.count, by: 4) {
      x += int16(i)
      y += int16(i + 2)
      result.append(CGPoint(x: Double(x) / Self.unit, y: Double(y) / Self.unit))
    }
    return result
  }
}

/// A peer's pending stroke as drawn here, clamped to this device's page.
struct InkPeerStroke: Identifiable, Equatable {
  let id: String
  let peer: UUID
  let page: String
  let marker: Bool
  let color: Color
  let width: CGFloat
  let points: [CGPoint]
}

/// Each packet replaces the entire trail. A missed update needs no replay.
struct InkPeer: Codable, Identifiable, Equatable {
  let id: UUID
  let name: String
  var page: String
  var sequence = 0
  var marker = false
  var drawing = false
  var points: [CGPoint] = []
  /// The sender's installed drawing commit. A change prompts peers to fetch it.
  var version: UUID? = nil
  /// Finished strokes not yet in `version`, oldest first.
  var strokes: [InkStrokePreview]? = nil
  /// IDs of strokes this sender recently undid before committing them. A
  /// stroke missing from `strokes` may only have been trimmed to fit.
  var undone: [String]? = nil
  var color: Color {
    let colors: [Color] = [.indigo, .pink, .teal, .orange, .purple, .blue]
    return colors[Int(id.uuid.0) % colors.count]
  }

  static func label(_ name: String, id: UUID) -> String {
    let clean = name.components(separatedBy: .controlCharacters).joined()
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let short = String(clean.prefix(24)).trimmingCharacters(in: .whitespacesAndNewlines)
    if !short.isEmpty && short.utf8.count <= 96 { return short }
    #if os(macOS)
      return "Mac · " + id.uuidString.prefix(4)
    #else
      return "iOS · " + id.uuidString.prefix(4)
    #endif
  }
}

@MainActor final class InkPresence: ObservableObject {
  @Published private(set) var peers: [InkPeer] = []
  @Published private(set) var previews: [InkPeerStroke] = []
  private(set) var local: InkPeer
  /// Called when a peer reports a drawing commit this device has not installed.
  var onRemoteCommit: (@MainActor () -> Void)?
  private var present = Set<String>()
  private var previewState: [String: (listed: Bool, at: ContinuousClock.Instant)] = [:]
  private var undone: [(id: String, at: ContinuousClock.Instant)] = []
  private static let maxLocalStrokes = 16
  private static let previewLifetime = Duration.seconds(10)
  private var seen: [UUID: ContinuousClock.Instant] = [:]
  private var changed = true
  private var heartbeat = ContinuousClock.now
  private var refresh = ContinuousClock.now
  private var lifted: ContinuousClock.Instant?
  private let context: Data
  private let key: SymmetricKey
  private let endpoint: URL
  private let token: String
  private let http = URLSession(configuration: .ephemeral)
  private var wire = LiveWire()
  private var activeRun: UUID?

  init(pair: SyncPair, file: UUID, name: String) throws {
    try pair.validate()
    guard pair.folderOnly != true, pair.invitation != true else {
      throw SyncFault.invalidConfiguration
    }
    let id = UUID()
    local = InkPeer(id: id, name: InkPeer.label(name, id: id), page: "")
    context = Data("cairn/ink-presence/v1/\(pair.share)/\(file)".utf8)
    let secret = SymmetricKey(data: pair.key)
    let room = HMAC<SHA256>.authenticationCode(for: context, using: secret)
      .map { String(format: "%02x", $0) }.joined()
    key = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: secret, salt: context,
      info: Data("cursor".utf8), outputByteCount: 32)
    endpoint = pair.server.appending(path: "v1/shares/\(pair.share)/live/\(room)")
    token = pair.token
  }

  deinit { http.invalidateAndCancel() }

  func move(_ point: CGPoint, on page: InkDocument.Page, marker: Bool, contact: Bool = true) {
    guard point.x.isFinite, point.y.isFinite else { return }
    if !contact || !local.drawing || page.id != local.page {
      local.points.removeAll(keepingCapacity: true)
    }
    local.page = page.id
    local.marker = marker
    local.drawing = contact
    lifted = contact ? nil : .now
    // Keep a bounded, progressively simplified trace even for long gestures.
    if local.points.count == 96 {
      local.points = stride(from: 0, to: 96, by: 2).map { local.points[$0] }
    }
    local.points.append(page.clamped(CGPoint(x: point.x.rounded(), y: point.y.rounded())))
    changed = true
  }

  func lift(cancelled: Bool = false) {
    local.drawing = false
    local.points = cancelled ? [] : Array(local.points.suffix(1))
    lifted = cancelled ? nil : .now
    changed = true
  }

  /// Publish strokes this editor just recorded until they are committed.
  func share(_ strokes: [InkDocument.Stroke], page: String) {
    let added = strokes.compactMap { InkStrokePreview($0, page: page) }
    guard !added.isEmpty else { return }
    var list = (local.strokes ?? []) + added
    if list.count > Self.maxLocalStrokes { list.removeFirst(list.count - Self.maxLocalStrokes) }
    local.strokes = list
    changed = true
  }

  /// Call whenever the editor's document or installed commit changes. Drops
  /// local previews that were committed or undone and peers' previews that
  /// this device now draws itself.
  func reconcile(
    current: InkDocument, installed: InkDocument, version: UUID,
    restored: InkContributions.Group? = nil
  ) {
    present = Set(current.pages.lazy.flatMap { $0.strokes.lazy.map(\.id) })
    let committed = Set(installed.pages.lazy.flatMap { $0.strokes.lazy.map(\.id) })
    if let restored {
      // A redo can restore already committed ink. Keep it out of the bounded preview list.
      share(restored.strokes.filter { !committed.contains($0.id) }, page: restored.page)
    }
    let pending = (local.strokes ?? []).filter {
      present.contains($0.id) && !committed.contains($0.id)
    }
    let strokes = pending.isEmpty ? nil : pending
    let now = ContinuousClock.now
    // A shared stroke that left the document without being committed was undone.
    for stroke in local.strokes ?? []
    where !present.contains(stroke.id) && !committed.contains(stroke.id) {
      undone.append((stroke.id, now))
    }
    undone.removeAll { present.contains($0.id) }
    if local.version != version || local.strokes != strokes {
      local.version = version
      local.strokes = strokes
      changed = true
    }
    publishUndone(now: now)
    settle(now: now)
  }

  /// Advertise undos for as long as peers may still show their previews.
  private func publishUndone(now: ContinuousClock.Instant) {
    undone.removeAll { $0.at.duration(to: now) >= Self.previewLifetime }
    if undone.count > Self.maxLocalStrokes {
      undone.removeFirst(undone.count - Self.maxLocalStrokes)
    }
    let ids = undone.isEmpty ? nil : undone.map(\.id)
    if local.undone != ids {
      local.undone = ids
      changed = true
    }
  }

  /// A preview stays until its stroke is drawn here or its sender reports
  /// undoing it. A sender may stop listing a preview because it committed
  /// the stroke or trimmed it to fit a packet, so absence alone proves
  /// nothing. Every preview is gone 10 s after it was last listed, so a
  /// stalled exchange cannot leave ghost ink behind.
  private func settle(now: ContinuousClock.Instant) {
    let kept = previews.filter { preview in
      guard !present.contains(preview.id), let state = previewState[preview.id] else {
        return false
      }
      return state.at.duration(to: now) < Self.previewLifetime
    }
    if kept != previews {
      previews = kept
      let ids = Set(kept.map(\.id))
      previewState = previewState.filter { ids.contains($0.key) }
    }
  }

  private func accept(_ peer: InkPeer, pages: [InkDocument.Page], now: ContinuousClock.Instant) {
    let listed = Set((peer.strokes ?? []).map(\.id))
    let undone = Set(peer.undone ?? []).subtracting(listed)
    if !undone.isEmpty {
      let kept = previews.filter { !($0.peer == peer.id && undone.contains($0.id)) }
      if kept.count != previews.count {
        let gone = Set(previews.map(\.id)).subtracting(kept.map(\.id))
        previews = kept
        for id in gone { previewState.removeValue(forKey: id) }
      }
    }
    for (id, state) in previewState where state.listed && !listed.contains(id)
      && previews.contains(where: { $0.id == id && $0.peer == peer.id })
    {
      previewState[id] = (false, now)
    }
    for stroke in peer.strokes ?? [] {
      if previewState[stroke.id] != nil {
        if previews.contains(where: { $0.id == stroke.id && $0.peer == peer.id }) {
          previewState[stroke.id] = (true, now)
        }
        continue
      }
      guard !present.contains(stroke.id), previews.count < 256, !stroke.id.isEmpty,
        stroke.id.utf8.count <= 64, stroke.rgba.count == 4, stroke.width.isFinite,
        (0.25...128).contains(stroke.width),
        let page = pages.first(where: { $0.id == stroke.page }),
        let points = stroke.decoded()
      else { continue }
      let c = stroke.rgba.map { Double($0) / 255 }
      previews.append(
        InkPeerStroke(
          id: stroke.id, peer: peer.id, page: page.id, marker: stroke.marker,
          color: Color(.sRGB, red: c[0], green: c[1], blue: c[2], opacity: c[3]),
          width: stroke.width, points: points.map { page.clamped($0) }))
      previewState[stroke.id] = (true, now)
    }
  }

  /// Newest previews win when a packet would exceed the relay's limit.
  func sealFitting(_ peer: InkPeer) throws -> String {
    var packet = peer
    while true {
      do {
        return try seal(packet)
      } catch SyncFault.tooLarge where packet.strokes != nil {
        packet.strokes?.removeFirst()
        if packet.strokes?.isEmpty == true { packet.strokes = nil }
      } catch SyncFault.tooLarge where packet.undone != nil {
        packet.undone = nil
      }
    }
  }

  func seal(_ peer: InkPeer) throws -> String {
    let bytes = try JSONEncoder().encode(peer)
    guard let data = try AES.GCM.seal(bytes, using: key, authenticating: context).combined,
      data.count <= 6144
    else { throw SyncFault.tooLarge }
    return data.base64EncodedString()
  }

  func receive(_ values: [String], pages: [InkDocument.Page], now: ContinuousClock.Instant = .now) {
    var next = peers
    var remoteCommit = false
    for value in values.prefix(64) {
      guard value.utf8.count <= 8192, let data = Data(base64Encoded: value),
        let bytes = try? AES.GCM.open(
          AES.GCM.SealedBox(combined: data), using: key, authenticating: context),
        let peer = try? JSONDecoder().decode(InkPeer.self, from: bytes),
        peer.id != local.id, peer.sequence > 0, peer.name == InkPeer.label(peer.name, id: peer.id),
        let page = pages.first(where: { $0.id == peer.page }),
        peer.points.count <= (peer.drawing ? 96 : 1),
        peer.points.allSatisfy({
          page.clamped($0) == $0
        }), (peer.strokes?.count ?? 0) <= Self.maxLocalStrokes,
        (peer.undone?.count ?? 0) <= Self.maxLocalStrokes,
        (peer.undone ?? []).allSatisfy({ $0.utf8.count <= 64 })
      else { continue }
      var stored = peer
      stored.strokes = nil
      stored.undone = nil
      let prior: UUID?
      if let i = next.firstIndex(where: { $0.id == peer.id }) {
        guard peer.sequence > next[i].sequence else { continue }
        prior = next[i].version
        next[i] = stored
      } else if next.count < 64 {
        prior = nil
        next.append(stored)
      } else {
        continue
      }
      if let version = peer.version, version != prior, version != local.version {
        remoteCommit = true
      }
      accept(peer, pages: pages, now: now)
      seen[peer.id] = now
    }
    if next != peers { peers = next }
    expire(now: now)
    if remoteCommit { onRemoteCommit?() }
  }

  func expire(now: ContinuousClock.Instant = .now) {
    for i in peers.indices.reversed() {
      let age = (seen[peers[i].id] ?? now).duration(to: now)
      if age >= .seconds(10) {
        seen.removeValue(forKey: peers.remove(at: i).id)
      } else if age >= .seconds(2), !peers[i].points.isEmpty {
        peers[i].points = []
        peers[i].drawing = false
      }
    }
    settle(now: now)
  }

  private func request(_ url: URL) -> URLRequest {
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
    req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    req.setValue("1", forHTTPHeaderField: "X-Cairn-Retention")
    req.setValue("2", forHTTPHeaderField: "X-Cairn-Live")
    return req
  }

  private func exchange(_ body: String? = nil) async throws -> [String] {
    let peer = local.id.inkPeer
    var parts = URLComponents(
      url: endpoint.appending(path: "socket"), resolvingAgainstBaseURL: false)
    parts?.scheme = endpoint.scheme == "https" ? "wss" : "ws"
    guard let url = parts?.url else { throw SyncFault.invalidConfiguration }
    let command =
      body.map { LiveWire.Command(action: "presence", body: $0, peer: peer) }
      ?? LiveWire.Command(action: "pull", after: 0)
    do {
      if let reply = try await wire.send(command, request: request(url)) {
        guard let status = reply.status, (200..<300).contains(status), reply.role == "editor"
        else { throw SyncFault.invalidResponse }
        return reply.data?.presence ?? []
      }
    } catch is URLError { try Task.checkCancellation() }
    try Task.checkCancellation()
    var req = request(
      body == nil
        ? endpoint.appending(queryItems: [.init(name: "after", value: "0")])
        : endpoint.appending(path: "presence/\(peer)"))
    if let body {
      req.httpMethod = "PUT"
      req.httpBody = Data(body.utf8)
    }
    let (data, response) = try await http.data(for: req, delegate: NoRedirect())
    guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
      response.value(forHTTPHeaderField: "X-Cairn-Role") == "editor"
    else { throw SyncFault.invalidResponse }
    return body == nil ? try JSONDecoder().decode(LivePage.self, from: data).presence : []
  }

  func tick(page: InkDocument.Page, pages: [InkDocument.Page]) async throws {
    if local.page != page.id {
      lift(cancelled: true)
      local.page = page.id
    }
    if let lifted, lifted.duration(to: .now) >= .seconds(1) { lift(cancelled: true) }
    publishUndone(now: .now)
    if changed || .now >= heartbeat {
      local.sequence += 1
      changed = false
      heartbeat = .now.advanced(by: .seconds(local.drawing ? 1 : 2))
      _ = try await exchange(sealFitting(local))
    }
    try Task.checkCancellation()
    if (wire.connected && wire.dirty) || .now >= refresh {
      let values = try await exchange()
      try Task.checkCancellation()
      receive(values, pages: pages)
      refresh = .now.advanced(by: wire.connected ? .seconds(2) : .milliseconds(300))
    }
  }

  func run(_ session: InkSession) async {
    guard let shared = session.together else { return }
    let run = UUID()
    activeRun = run
    defer {
      if activeRun == run {
        activeRun = nil
        lift(cancelled: true)
        peers = []
        previews = []
        previewState.removeAll()
        undone.removeAll()
        local.undone = nil
        seen.removeAll()
        refresh = .now
        wire = LiveWire()
      }
    }
    while !Task.isCancelled, activeRun == run, shared.generation == SavedPair.generation,
      !shared.paused
    {
      do {
        try await tick(page: session.current.page, pages: session.current.document.pages)
        try await Task.sleep(for: .milliseconds(50))
      } catch {
        if Task.isCancelled { return }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }
}

struct InkParticipants: View {
  @ObservedObject var presence: InkPresence
  let pages: [InkDocument.Page]

  var body: some View {
    Menu {
      Text("You · \(presence.local.name)")
      ForEach(presence.peers) { peer in
        if let index = pages.firstIndex(where: { $0.id == peer.page }) {
          Label {
            Text("\(peer.name) · Page \(index + 1)")
          } icon: {
            Image(systemName: peer.drawing ? "pencil.tip" : "circle.fill").foregroundStyle(
              peer.color)
          }
        }
      }
    } label: {
      Label("\(presence.peers.count + 1)", systemImage: "person.2")
    }
    .accessibilityLabel("Drawing together, \(presence.peers.count + 1) participants")
    .task {
      while !Task.isCancelled {
        presence.expire()
        try? await Task.sleep(for: .milliseconds(250))
      }
    }
  }
}

struct InkPeerOverlay: View {
  @ObservedObject var presence: InkPresence
  let page: String
  let scale: CGFloat
  var offset: CGPoint = .zero

  private func project(_ point: CGPoint) -> CGPoint {
    CGPoint(x: point.x * scale - offset.x, y: point.y * scale - offset.y)
  }

  var body: some View {
    GeometryReader { geo in
      // Approximates PencilKit's ink until the committed stroke replaces it.
      ForEach(presence.previews.filter { $0.page == page }) { stroke in
        Path { path in
          let points = stroke.points.map(project)
          path.move(to: points[0])
          path.addLines(points.count == 1 ? [points[0], points[0]] : points)
        }
        .stroke(
          stroke.color,
          style: StrokeStyle(
            lineWidth: max(0.5, stroke.width * scale), lineCap: .round, lineJoin: .round)
        )
        .opacity(stroke.marker ? 0.5 : 1)
      }
      ForEach(presence.peers) { peer in
        if peer.page == page, let last = peer.points.last {
          let tip = project(last)
          if peer.drawing {
            Path { $0.addLines(peer.points.map(project)) }
              .stroke(
                peer.color.opacity(peer.marker ? 0.32 : 0.72),
                style: StrokeStyle(
                  lineWidth: max(1, (peer.marker ? 12 : 2) * scale),
                  lineCap: .round, lineJoin: .round))
          }
          if CGRect(origin: .zero, size: geo.size).contains(tip) {
            Circle().fill(peer.color).frame(width: 10, height: 10)
              .overlay(Circle().stroke(.white, lineWidth: 1.5)).position(tip)
            Text(verbatim: peer.name).font(.caption2.bold()).lineLimit(1)
              .foregroundStyle(.primary).padding(.horizontal, 6).padding(.vertical, 3)
              .background(.regularMaterial, in: Capsule())
              .overlay(Capsule().stroke(peer.color, lineWidth: 1))
              .frame(width: 110)
              .position(
                x: min(max(tip.x, 55), geo.size.width - 55),
                y: tip.y < 32 ? tip.y + 21 : tip.y - 21)
          }
        }
      }
    }.clipped().allowsHitTesting(false).accessibilityHidden(true)
  }
}
