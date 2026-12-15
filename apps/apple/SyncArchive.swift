import CryptoKit
import Foundation

struct SyncVersion: Identifiable, Codable, Sendable {
  let id: UUID
  let date: Date
  let parent: UUID?
  let manifest: [Data]
}

/// Only a committed manifest can expose a file. Parts from interrupted uploads
/// stay reusable on the next attempt and are never interpreted as user paths.
struct SyncArchive: Sendable {
  private struct Entry: Codable {
    let id: UUID
    let path: String
    let parts: [Data]
  }

  let transport: PrivateSync
  private var parts: [Data: Int] = [:]
  private(set) var history: [SyncVersion] = []
  private var indexed = 0

  init(_ transport: PrivateSync) { self.transport = transport }

  mutating func refresh() async throws {
    while try await transport.pullOne() != nil { try Task.checkCancellation() }
    let end = await transport.received
    while indexed < end {
      let item = try await transport.revision(at: indexed + 1)
      switch item.path {
      case ":part":
        parts[Data(SHA256.hash(data: item.bytes))] = indexed + 1
      case ":snapshot":
        let version = try JSONDecoder().decode(SyncVersion.self, from: item.bytes)
        guard version.id == item.fileID, version.parent == history.last?.id,
          !history.contains(where: { $0.id == version.id })
        else { throw SyncFault.historyChanged }
        history.append(version)
      default: throw SyncFault.invalidResponse
      }
      indexed += 1
    }
  }

  private func read(_ hashes: [Data]) async throws -> Data {
    var bytes = Data()
    for hash in hashes {
      guard let seq = parts[hash] else { throw SyncFault.historyChanged }
      let part = try await transport.revision(at: seq)
      guard Data(SHA256.hash(data: part.bytes)) == hash else { throw SyncFault.historyChanged }
      bytes.append(part.bytes)
    }
    return bytes
  }

  func files(_ id: UUID?) async throws -> [SyncRevision] {
    guard let id else { return [] }
    guard let version = history.first(where: { $0.id == id }) else {
      throw SyncFault.historyChanged
    }
    let manifest = try await read(version.manifest)
    let entries = try JSONDecoder().decode([Entry].self, from: manifest)
    var result: [SyncRevision] = []
    var ids = Set<UUID>()
    var names = Set<String>()
    for entry in entries {
      guard ids.insert(entry.id).inserted, names.insert(linkKey(path: entry.path)).inserted
      else { throw SyncFault.invalidResponse }
      result.append(
        SyncRevision(fileID: entry.id, path: entry.path, bytes: try await read(entry.parts)))
    }
    return result
  }

  private mutating func upload(_ bytes: Data) async throws -> [Data] {
    let size = 384 * 1024
    var hashes: [Data] = []
    for start in stride(from: 0, to: bytes.count, by: size) {
      try Task.checkCancellation()
      let part = bytes.subdata(in: start..<min(start + size, bytes.count))
      let hash = Data(SHA256.hash(data: part))
      hashes.append(hash)
      if parts[hash] == nil {
        try await transport.enqueue(SyncRevision(fileID: UUID(), path: ":part", bytes: part))
        try await transport.push()
        try await refresh()
        guard parts[hash] != nil else { throw SyncFault.historyChanged }
      }
    }
    return hashes
  }

  mutating func publish(_ files: [SyncRevision], id: UUID, parent: UUID?) async throws {
    // Only parts enter the persistent transport queue. Replaying them is harmless.
    try await transport.push()
    try await refresh()
    guard history.last?.id == parent else { throw SyncFault.historyChanged }
    var entries: [Entry] = []
    for file in files.sorted(by: { $0.path < $1.path }) {
      let hashes = try await upload(file.bytes)
      entries.append(Entry(id: file.fileID, path: file.path, parts: hashes))
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let hashes = try await upload(encoder.encode(entries))
    guard history.last?.id == parent else { throw SyncFault.historyChanged }
    let version = SyncVersion(id: id, date: Date(), parent: parent, manifest: hashes)
    try await transport.publish(
      SyncRevision(fileID: id, path: ":snapshot", bytes: encoder.encode(version)))
    try await refresh()
    guard history.last?.id == id else { throw SyncFault.historyChanged }
  }
}
