import Foundation

/// One ordered request stream per editor. A change notification is an
/// invalidation, never a substitute for fetching the committed sequence.
@MainActor final class LiveWire {
  struct Command: Encodable {
    let action: String
    var after: Int?
    var body: String?
    var peer: String?
  }

  struct Reply: Decodable {
    let status: Int?
    let role: String?
    let changed: Bool?
    let data: LivePage?
  }

  private let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
  private var socket: URLSessionWebSocketTask?
  private var response: CheckedContinuation<Reply, Error>?
  private var timeout: Task<Void, Never>?
  private var retry = ContinuousClock.now
  private var failures = 0
  private(set) var dirty = true
  private(set) var connected = false

  deinit { session.invalidateAndCancel() }

  private func fail(_ task: URLSessionWebSocketTask) {
    guard socket === task else { return }
    socket = nil
    connected = false
    dirty = true
    failures = min(failures + 1, 5)
    retry = .now.advanced(by: .seconds(1 << failures))
    task.cancel(with: .goingAway, reason: nil)
    timeout?.cancel()
    response?.resume(throwing: URLError(.networkConnectionLost))
    response = nil
  }

  private func receive(_ task: URLSessionWebSocketTask) {
    Task { [weak self] in
      do {
        let message = try await task.receive()
        guard let self, self.socket === task else { return }
        let bytes: Data
        switch message {
        case .data(let data): bytes = data
        case .string(let text): bytes = Data(text.utf8)
        @unknown default: throw SyncFault.invalidResponse
        }
        let reply = try JSONDecoder().decode(Reply.self, from: bytes)
        if reply.changed == true {
          self.dirty = true
        } else {
          guard let response = self.response, reply.status != nil else {
            throw SyncFault.invalidResponse
          }
          self.connected = true
          self.failures = 0
          self.timeout?.cancel()
          self.response = nil
          response.resume(returning: reply)
        }
        self.receive(task)
      } catch { self?.fail(task) }
    }
  }

  func send(_ command: Command, request: URLRequest) async throws -> Reply? {
    guard .now >= retry else { return nil }
    guard response == nil else { throw SyncFault.busy }
    let payload = try JSONEncoder().encode(command)
    if socket == nil {
      let task = session.webSocketTask(with: request)
      task.maximumMessageSize = 8 * 1024 * 1024
      socket = task
      task.resume()
      receive(task)
    }
    guard let task = socket else { return nil }
    if command.action == "pull" || command.action == "ink" { dirty = false }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        response = continuation
        timeout = Task { [weak self] in
          do { try await Task.sleep(for: .seconds(8)) } catch { return }
          self?.fail(task)
        }
        Task { [weak self] in
          do { try await task.send(.data(payload)) } catch { self?.fail(task) }
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.fail(task) }
    }
  }
}
