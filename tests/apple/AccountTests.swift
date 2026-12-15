import XCTest

@testable import Cairn

/// Answers account requests in-process. Counts refreshes so tests can prove a
/// rotated refresh token is never presented twice.
final class AccountStub: URLProtocol, @unchecked Sendable {
  nonisolated(unsafe) static var refreshes = 0
  nonisolated(unsafe) static var actions: [String] = []
  nonisolated(unsafe) static var refreshStatus = 200
  nonisolated(unsafe) static var lock = NSLock()

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    var body = request.httpBody ?? Data()
    if body.isEmpty, let stream = request.httpBodyStream {
      stream.open()
      var buffer = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let n = stream.read(&buffer, maxLength: buffer.count)
        if n <= 0 { break }
        body.append(buffer, count: n)
      }
      stream.close()
    }
    let fields = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    let action = fields["action"] as? String ?? ""
    Self.lock.lock()
    Self.actions.append(action)
    var status = 200
    var reply: [String: Any] = [:]
    let now = Int(Date().timeIntervalSince1970)
    switch action {
    case "refresh":
      Self.refreshes += 1
      status = Self.refreshStatus
      reply = [
        "session": "s", "access": "access\(Self.refreshes)", "refresh": "refresh\(Self.refreshes)",
        "access_expires": now + 900, "refresh_expires": now + 86400,
      ]
    case "sessions":
      let ok = request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer access") == true
      status = ok ? 200 : 401
      reply = ["sessions": []]
    default: status = 400
    }
    Self.lock.unlock()
    let response = HTTPURLResponse(
      url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
    client?.urlProtocolDidFinishLoading(self)
  }
}

final class TokenBox: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String: AccountTokens] = [:]
  func get(_ key: String) -> AccountTokens? { lock.withLock { values[key] } }
  func set(_ key: String, _ value: AccountTokens?) { lock.withLock { values[key] = value } }
}

final class AccountTests: XCTestCase {
  private let server = URL(string: "https://sync.example.com:8443/some/path")!

  private func client(_ box: TokenBox) -> AccountClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AccountStub.self]
    return AccountClient(
      session: URLSession(configuration: configuration), store: { box.get($0) },
      save: { box.set($0, $1) })
  }

  override func setUp() {
    AccountStub.refreshes = 0
    AccountStub.actions = []
    AccountStub.refreshStatus = 200
  }

  func testOriginIgnoresPathAndRejectsPlainHTTP() throws {
    XCTAssertEqual(try AccountKeychain.origin(server), "https://sync.example.com:8443")
    XCTAssertEqual(
      try AccountClient.endpoint(server).absoluteString, "https://sync.example.com:8443/v1/account")
    XCTAssertNoThrow(try AccountKeychain.origin(URL(string: "http://127.0.0.1:47392")!))
    XCTAssertThrowsError(try AccountKeychain.origin(URL(string: "http://sync.example.com")!))
    XCTAssertThrowsError(try AccountKeychain.origin(URL(string: "https://me:pw@sync.example.com")!))
  }

  func testRequestIsNativeOnly() throws {
    let request = try AccountClient.request(
      server, bearer: "abc", body: ["action": .text("me"), "credentials": .flag(true)])
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Cairn-Account"), "1")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer abc")
    XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
    let body = try XCTUnwrap(
      JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
    XCTAssertEqual(body["credentials"] as? Bool, true)
  }

  func testExpiredAccessRotatesOnceForConcurrentCalls() async throws {
    let box = TokenBox()
    let origin = try AccountKeychain.origin(server)
    let user = AccountUser(id: "u", name: "Reader", email: "r@example.org", admin: false)
    box.set(
      origin,
      AccountTokens(
        session: "s", access: "old", refresh: "first", accessExpires: 0,
        refreshExpires: Int64(Date().timeIntervalSince1970) + 86400, user: user))
    let client = client(box)
    async let a = client.sessions(server)
    async let b = client.sessions(server)
    _ = try await (a, b)
    XCTAssertEqual(AccountStub.refreshes, 1)
    XCTAssertEqual(box.get(origin)?.refresh, "refresh1")
    XCTAssertEqual(box.get(origin)?.user, user, "Rotation keeps the cached profile")
  }

  func testRejectedRefreshSignsOutAndForgetsTokens() async throws {
    let box = TokenBox()
    let origin = try AccountKeychain.origin(server)
    box.set(
      origin,
      AccountTokens(
        session: "s", access: "old", refresh: "spent", accessExpires: 0, refreshExpires: 0))
    AccountStub.refreshStatus = 401
    do {
      _ = try await client(box).sessions(server)
      XCTFail("Expected sign-out")
    } catch let fault as AccountFault {
      XCTAssertEqual(fault, .signedOut)
    }
    XCTAssertNil(box.get(origin))
  }

  func testUnsignedServersAreNotLinked() async throws {
    let pair = SyncPair(
      server: server, share: String(repeating: "a", count: 32),
      token: String(repeating: "b", count: 64), key: Data(repeating: 1, count: 32))
    await client(TokenBox()).linkIfSignedIn(pair)
    XCTAssertTrue(AccountStub.actions.isEmpty)
  }
}
