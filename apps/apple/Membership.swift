import CryptoKit
import Foundation

struct ShareMember: Codable, Identifiable, Sendable {
  let id: String
  let label: String
  let role: String
  let pending: Bool
  let expires: Int

  /// The label as untrusted plain text. Other members choose labels, and
  /// servers before #49 accepted bidirectional overrides, which could make one
  /// label read like another (for example in the revoke dialog).
  /// Always render this with `Text(verbatim:)`, never as Markdown.
  var displayLabel: String {
    let shown = String(label.unicodeScalars.filter { !Self.isBidiControl($0) }.map(Character.init))
    return Self.hasVisibleContent(shown) ? shown : "Unnamed device"
  }

  /// False for labels made only of whitespace and invisible format
  /// characters (such as U+200D, U+2060, U+FEFF), which would render blank.
  /// Joined emoji still count because they contain visible scalars.
  static func hasVisibleContent(_ label: String) -> Bool {
    label.unicodeScalars.contains {
      !$0.properties.isWhitespace && $0.properties.generalCategory != .format
        && $0.properties.generalCategory != .control
    }
  }

  /// Labels this client will send: visible, at most 100 bytes, and free of
  /// controls, line separators and invisible format characters. U+200D stays
  /// allowed so joined emoji work. Revoke dialogs also show the device ID.
  static func acceptsInvitationLabel(_ label: String) -> Bool {
    hasVisibleContent(label) && label.utf8.count <= 100
      && !label.unicodeScalars.contains {
        switch $0.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        case .format: $0.value != 0x200D
        default: false
        }
      }
  }

  static func isBidiControl(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: true
    default: false
    }
  }
}

struct Membership: Decodable, Sendable {
  let epoch: Int
  let version: Int
  let head: String
  let members: [ShareMember]
  let role: String
  let id: String?
  let wrapped: String?
}

private struct MemberChange: Encodable {
  let action: String
  let id: String
  var version: Int?
  var label: String?
  var role: String?
  var ticket: String?
  var device: String?
  var wrapped: [String: String]?
}

extension SyncPair {
  static func randomToken() -> String {
    SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
  }

  private static func digest(_ token: String) -> String {
    SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  func pairPrivateDevice() async throws -> String {
    try validate()
    guard folderOnly != true else { throw SyncFault.invalidConfiguration }
    let device = Self.randomToken()
    let code = SyncPair(server: server, share: share, token: device, key: key)
    var request = URLRequest(
      url: server.appending(path: "v1/shares/\(share)/private-devices/\(Self.digest(device))"),
      cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
    request.httpMethod = "PUT"
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let (_, response) = try await session.data(for: request, delegate: NoRedirect())
    guard let http = response as? HTTPURLResponse else { throw SyncFault.invalidResponse }
    guard http.statusCode == 204 else { throw SyncFault.http(http.statusCode) }
    return try JSONEncoder().encode(code).base64EncodedString()
  }

  private func derive(_ purpose: String) -> Data {
    HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: key), salt: Data(share.utf8),
      info: Data(("cairn/folder/v1/" + purpose).utf8), outputByteCount: 32
    ).withUnsafeBytes { Data($0) }
  }

  private func context(_ id: String, _ epoch: Int) -> Data {
    Data("cairn/keys/v1/\(share)/\(id)/\(epoch)".utf8)
  }

  private func request(_ change: MemberChange? = nil) async throws -> Data {
    guard folderOnly == true else { throw SyncFault.invalidConfiguration }
    try validate()
    var request = URLRequest(
      url: server.appending(path: "v1/shares/\(share)/members"),
      cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    if let change {
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONEncoder().encode(change)
    }
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let (bytes, response) = try await session.data(for: request, delegate: NoRedirect())
    guard let http = response as? HTTPURLResponse else { throw SyncFault.invalidResponse }
    guard http.statusCode == (change == nil ? 200 : 204) else {
      throw SyncFault.http(http.statusCode)
    }
    return bytes
  }

  func membership() async throws -> Membership {
    let report = try JSONDecoder().decode(Membership.self, from: try await request())
    guard (0...1024).contains(report.epoch), (report.role == "owner") == (owner == true)
    else { throw SyncFault.invalidResponse }
    return report
  }

  func keys(_ report: Membership) throws -> [Data] {
    if owner == true { return (0...report.epoch).map { derive("epoch/\($0)") } }
    guard let memberID, memberID == report.id, let value = report.wrapped,
      let sealed = Data(base64Encoded: value)
    else { throw SyncFault.invalidResponse }
    let plain = try AES.GCM.open(
      AES.GCM.SealedBox(combined: sealed), using: SymmetricKey(data: key),
      authenticating: context(memberID, report.epoch))
    guard plain.count == 32 * (report.epoch + 1) else { throw SyncFault.invalidResponse }
    return stride(from: 0, to: plain.count, by: 32).map { plain.subdata(in: $0..<($0 + 32)) }
  }

  private func wrap(_ material: Data, for id: String, epoch: Int) throws -> String {
    let sealed = try AES.GCM.seal(
      material, using: SymmetricKey(data: derive("member/" + id)),
      authenticating: context(id, epoch))
    guard let data = sealed.combined else { throw SyncFault.invalidResponse }
    return data.base64EncodedString()
  }

  func invite(_ report: Membership, label: String, role: String) async throws -> String {
    guard owner == true else { throw SyncFault.invalidConfiguration }
    let id = String(Self.randomToken().prefix(32))
    let ticket = Self.randomToken()
    let wrapped = try wrap(Data(keys(report).joined()), for: id, epoch: report.epoch)
    _ = try await request(
      MemberChange(
        action: "invite", id: id, version: report.version,
        label: label, role: role, ticket: Self.digest(ticket), wrapped: [id: wrapped]))
    let code = SyncPair(
      server: server, share: share, token: ticket, key: derive("member/" + id),
      folderOnly: true, memberID: id, invitation: true)
    return try JSONEncoder().encode(code).base64EncodedString()
  }

  func claim(device: String = SyncPair.randomToken()) async throws -> SyncPair {
    guard invitation == true, let memberID, owner != true else {
      throw SyncFault.invalidConfiguration
    }
    let claimed = SyncPair(
      server: server, share: share, token: device, key: key, folderOnly: true, memberID: memberID)
    try claimed.validate()
    do {
      _ = try await request(
        MemberChange(action: "claim", id: memberID, device: Self.digest(device)))
    } catch SyncFault.http(403) {
      // A previous attempt may have committed before its response was lost.
      // Only the device with the saved secret can authenticate this membership.
      _ = try claimed.keys(await claimed.membership())
    }
    return claimed
  }

  func changeRole(_ report: Membership, id: String, role: String) async throws {
    guard owner == true else { throw SyncFault.invalidConfiguration }
    _ = try await request(MemberChange(action: "role", id: id, version: report.version, role: role))
  }

  func revoke(_ report: Membership, id: String) async throws {
    guard owner == true else { throw SyncFault.invalidConfiguration }
    let next = report.epoch + 1
    var material = Data(try keys(report).joined())
    material.append(derive("epoch/\(next)"))
    var wrapped: [String: String] = [:]
    for member in report.members where member.id != id {
      wrapped[member.id] = try wrap(material, for: member.id, epoch: next)
    }
    _ = try await request(
      MemberChange(action: "revoke", id: id, version: report.version, wrapped: wrapped))
  }
}
