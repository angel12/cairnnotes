import Foundation

enum NoteError: LocalizedError {
  case unavailable, changed, unsafePath, invalidText

  var errorDescription: String? {
    switch self {
    case .unavailable: "Download this note or restore folder access, then reopen it."
    case .changed: "The file changed on disk. Copy your edits before reloading."
    case .unsafePath: "This note is no longer a regular file inside the vault."
    case .invalidText: "This file is not UTF-8 Markdown."
    }
  }
}

/// File coordination and compare-before-replace for one selected vault.
struct NoteFile {
  let root: URL
  let url: URL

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

  func read() throws -> Data {
    try validate(url)
    var error: NSError?
    var result: Result<Data, Error>?
    NSFileCoordinator().coordinate(readingItemAt: url, error: &error) { file in
      result = Result {
        try validate(file)
        return try Data(contentsOf: file)
      }
    }
    if let error { throw error }
    guard let result else { throw NoteError.unavailable }
    return try result.get()
  }

  func replace(_ data: Data, expecting original: Data) throws {
    try validate(url)
    var error: NSError?
    var result: Result<Void, Error>?
    NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) {
      file in
      result = Result {
        try validate(file)
        guard try Data(contentsOf: file) == original else { throw NoteError.changed }
        try data.write(to: file, options: .atomic)
      }
    }
    if let error { throw error }
    guard let result else { throw NoteError.unavailable }
    try result.get()
  }
}

enum SampleSync {
  static func exchange(_ local: Replica, server: URL) async throws -> Replica {
    var request = URLRequest(url: server.appending(path: "fixture/welcome"))
    request.httpMethod = "POST"
    request.timeoutInterval = 5
    let (data, response) = try await URLSession.shared.upload(for: request, from: local.bytes)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw URLError(.badServerResponse)
    }
    return try merge(state: local.bytes, remote: data)
  }
}
