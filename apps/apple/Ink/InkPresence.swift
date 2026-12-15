import CryptoKit
import SwiftUI

/// Each packet replaces the entire trail. A missed update needs no replay.
struct InkPeer: Codable, Identifiable, Equatable {
  let id: UUID
  let name: String
  var page: String
  var sequence = 0
  var marker = false
  var drawing = false
  var points: [CGPoint] = []
  var color: Color {
    let colors: [Color] = [.indigo, .pink, .teal, .orange, .purple, .blue]
    return colors[Int(id.uuid.0) % colors.count]
  }

  static func label(_ name: String, id: UUID) -> String {
    let clean = name.components(separatedBy: .controlCharacters).joined()
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let short = String(clean.prefix(24))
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
  private(set) var local: InkPeer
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
    local.points.append(
      CGPoint(
        x: min(page.width, max(0, point.x)).rounded(),
        y: min(page.height, max(0, point.y)).rounded()))
    changed = true
  }

  func lift(cancelled: Bool = false) {
    local.drawing = false
    local.points = cancelled ? [] : Array(local.points.suffix(1))
    lifted = cancelled ? nil : .now
    changed = true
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
    for value in values.prefix(64) {
      guard value.utf8.count <= 8192, let data = Data(base64Encoded: value),
        let bytes = try? AES.GCM.open(
          AES.GCM.SealedBox(combined: data), using: key, authenticating: context),
        let peer = try? JSONDecoder().decode(InkPeer.self, from: bytes),
        peer.id != local.id, peer.sequence > 0, peer.name == InkPeer.label(peer.name, id: peer.id),
        let page = pages.first(where: { $0.id == peer.page }),
        peer.points.count <= (peer.drawing ? 96 : 1),
        peer.points.allSatisfy({
          (0...page.width).contains($0.x) && (0...page.height).contains($0.y)
        })
      else { continue }
      if let i = next.firstIndex(where: { $0.id == peer.id }) {
        guard peer.sequence > next[i].sequence else { continue }
        next[i] = peer
      } else if next.count < 64 {
        next.append(peer)
      } else {
        continue
      }
      seen[peer.id] = now
    }
    if next != peers { peers = next }
    expire(now: now)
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
    if changed || .now >= heartbeat {
      local.sequence += 1
      changed = false
      heartbeat = .now.advanced(by: .seconds(local.drawing ? 1 : 2))
      _ = try await exchange(seal(local))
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
