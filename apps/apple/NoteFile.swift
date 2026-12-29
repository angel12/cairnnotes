import Foundation

enum NoteError: LocalizedError {
  case unavailable, changed, unsafePath, invalidText, tooLarge

  var errorDescription: String? {
    switch self {
    case .unavailable: "Download this note or restore folder access, then reopen it."
    case .changed: "The file changed on disk. Copy your edits before reloading."
    case .unsafePath: "This note is no longer a regular file inside the vault."
    case .tooLarge: "The drawing exceeds the 16 MiB reading limit."
    case .invalidText: "This file is not UTF-8 Markdown."
    }
  }
}

/// Owned by one VaultSync actor. Only used inside coordinated automatic
/// previews. Apply, recovery checks and manual scans always read from disk.
final class PollReadCache {
  private struct Stamp: Equatable {
    let identity: Data
    let generation: Data
    let size: Int
    let modified: Date

    init?(_ file: URL) {
      // Never consult resource values cached by an earlier enumeration.
      guard let info = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [
        .volumeIsLocalKey, .fileResourceIdentifierKey,
        .generationIdentifierKey, .fileSizeKey, .contentModificationDateKey,
      ]), info.volumeIsLocal == true, !FileManager.default.isUbiquitousItem(at: file),
        let identity = info.fileResourceIdentifier as? Data,
        let generation = info.generationIdentifier as? Data,
        let size = info.fileSize, let modified = info.contentModificationDate
      else { return nil }
      self.identity = identity
      self.generation = generation
      self.size = size
      self.modified = modified
    }
  }

  private var entries: [Data: (Stamp, Data)] = [:]
  private var remaining = 16 * 1024 * 1024
  private let started = ContinuousClock.now
  var expired: Bool { started.duration(to: .now) >= .seconds(60) }
  private(set) var reusedBytes = 0

  fileprivate func read(_ file: URL) throws -> Data {
    let key = Data(file.path.utf8)
    if let (stamp, bytes) = entries[key] {
      if Stamp(file) == stamp {
        reusedBytes += bytes.count
        return bytes
      }
      remaining += bytes.count
      entries.removeValue(forKey: key)
    }
    guard entries.count < 4096, remaining > 0, let stamp = Stamp(file), stamp.size <= remaining
    else { return try Data(contentsOf: file) }
    let bytes = try Data(contentsOf: file)
    if bytes.count == stamp.size, Stamp(file) == stamp {
      entries[key] = (stamp, bytes)
      remaining -= bytes.count
    }
    return bytes
  }
}

/// File coordination and compare-before-replace for one selected vault.
struct NoteFile {
  let root: URL
  let url: URL

  static func coordinated<T>(_ result: Result<T, Error>?, error: NSError?) throws -> T {
    if let error { throw error }
    guard let result else { throw NoteError.unavailable }
    return try result.get()
  }

  static func check(readable: Bool, download: URLUbiquitousItemDownloadingStatus?) throws {
    guard readable, download != .notDownloaded else { throw NoteError.unavailable }
  }

  private func validate(_ file: URL) throws {
    let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    let path = file.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    guard path.starts(with: base), path.count > base.count else { throw NoteError.unsafePath }
    // Resource values can survive replacement on a reused URL.
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular else {
      throw NoteError.unsafePath
    }
    let info = try URL(fileURLWithPath: file.path).resourceValues(forKeys: [
      .isSymbolicLinkKey, .isRegularFileKey, .isReadableKey, .ubiquitousItemDownloadingStatusKey,
    ])
    guard info.isSymbolicLink == false, info.isRegularFile == true else {
      throw NoteError.unsafePath
    }
    try Self.check(
      readable: info.isReadable == true, download: info.ubiquitousItemDownloadingStatus)
  }

  func read(
    limit: Int? = nil, coordinator: NSFileCoordinator = NSFileCoordinator(),
    pollCache: PollReadCache? = nil
  ) throws -> Data {
    try validate(url)
    var error: NSError?
    var result: Result<Data, Error>?
    coordinator.coordinate(readingItemAt: url, error: &error) { file in
      result = Result {
        try validate(file)
        if let limit {
          let handle = try FileHandle(forReadingFrom: file)
          defer { try? handle.close() }
          let bytes = try handle.read(upToCount: limit + 1) ?? Data()
          guard bytes.count <= limit else { throw NoteError.tooLarge }
          return bytes
        }
        if let pollCache { return try pollCache.read(file) }
        return try Data(contentsOf: file)
      }
    }
    return try NoteFile.coordinated(result, error: error)
  }

  func replace(_ data: Data, expecting original: Data, writeLock: NSLock? = nil, beforeWrite: () throws -> Void = {}) throws {
    try validate(url)
    var error: NSError?
    var result: Result<Void, Error>?
    NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) {
      file in
      result = Result {
        try validate(file)
        guard try Data(contentsOf: file) == original else { throw NoteError.changed }
        writeLock?.lock()
        defer { writeLock?.unlock() }
        try beforeWrite()
        try data.write(to: file, options: .atomic)
      }
    }
    try NoteFile.coordinated(result, error: error)
  }
}

#if DEBUG
/// Exchanges the bundled sample with the development fixture relay. The relay
/// is unauthenticated, so this path exists only in debug builds and only talks
/// to loopback.
enum SampleSync {
  static func exchange(_ local: Replica, server: URL) async throws -> Replica {
    guard server.scheme == "http", server.host() == "127.0.0.1" else {
      throw URLError(.unsupportedURL)
    }
    var request = URLRequest(url: server.appending(path: "fixture/welcome"))
    request.httpMethod = "POST"
    request.timeoutInterval = 5
    let (data, response) = try await URLSession.shared.upload(
      for: request, from: local.bytes, delegate: NoRedirects())
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw URLError(.badServerResponse)
    }
    return try merge(state: local.bytes, remote: data)
  }

  /// A loopback service must not bounce the sample to another host.
  private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? { nil }
  }
}
#endif

/// The file and Yrs checkpoint live in different directories. Keep the exact
/// remote operations until BOTH replacements have completed, even across restart.
struct SampleStore {
  let file: NoteFile
  let state: URL
  private var journal: URL { state.appendingPathExtension("pending") }
  var pending: Bool { FileManager.default.fileExists(atPath: journal.path) }

  private struct Pending: Codable {
    let before: Data
    let update: Data
  }

  func prepare(original: Data, seed: URL) throws -> Replica {
    guard !pending, try file.read() == original else { throw NoteError.changed }
    let input = FileManager.default.fileExists(atPath: state.path) ? state : seed
    guard let text = String(data: original, encoding: .utf8) else { throw NoteError.invalidText }
    let local = try edit(state: Data(contentsOf: input), body: text, name: "Welcome.md")
    // A dropped response must retry the same operation IDs.
    try local.bytes.write(to: state, options: .atomic)
    return local
  }

  func stage(_ remote: Replica, expecting original: Data) throws {
    guard !pending, try file.read() == original else { throw NoteError.changed }
    let transaction = Pending(before: original, update: remote.bytes)
    try JSONEncoder().encode(transaction).write(to: journal, options: .atomic)
  }

  @discardableResult func resume() throws -> Data? {
    guard pending else { return nil }
    let transaction = try JSONDecoder().decode(Pending.self, from: Data(contentsOf: journal))
    let replica = try merge(state: Data(), remote: transaction.update)
    let after = Data(replica.body.utf8)
    if try file.read() != after { try file.replace(after, expecting: transaction.before) }
    try transaction.update.write(to: state, options: .atomic)
    try FileManager.default.removeItem(at: journal)
    return after
  }
}
