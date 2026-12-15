import CryptoKit
import Foundation

struct SyncVersion: Identifiable, Codable, Sendable {
  let id: UUID
  let date: Date
  let parent: UUID?
  let manifest: [Data]
  struct Checkpoint: Codable, Sendable { let base: String }
  var checkpoint: Checkpoint? = nil
  var inkFile: UUID? = nil
}

/// Only a committed manifest can expose a file. Parts from interrupted uploads
/// stay reusable on the next attempt and are never interpreted as user paths.
struct SyncArchive: Sendable {
  private struct Entry: Codable, Equatable {
    let id: UUID
    let path: String
    let parts: [Data]
    var lineage: UUID?
    var replica: [Data]?
  }

  let transport: PrivateSync
  private var parts: [Data: Int] = [:]
  private(set) var history: [SyncVersion] = []
  private(set) var snapshotOperations: [UUID: String] = [:]
  private var indexed = 0
  private var reuseFrom = 1
  private var operationNumbers: [String: Int] = [:]

  init(_ transport: PrivateSync) { self.transport = transport }

  mutating func refresh() async throws {
    while try await transport.pullOne() != nil { try Task.checkCancellation() }
    let end = await transport.received
    let first = await transport.firstSequence
    if indexed == 0 { indexed = first - 1 }
    while indexed < end {
      try Task.checkCancellation()
      let (operation, item) = try await transport.record(at: indexed + 1)
      operationNumbers[operation] = indexed + 1
      switch item.path {
      case ":part":
        parts[Data(SHA256.hash(data: item.bytes))] = indexed + 1
      case ":snapshot":
        let version = try JSONDecoder().decode(SyncVersion.self, from: item.bytes)
        let pruned = history.isEmpty && first > 1
        if let checkpoint = version.checkpoint {
          guard let base = operationNumbers[checkpoint.base], base < indexed + 1,
            !pruned || base == first
          else { throw SyncFault.historyChanged }
          reuseFrom = base
        } else if pruned {
          throw SyncFault.historyChanged
        }
        guard version.id == item.fileID, pruned || version.parent == history.last?.id,
          snapshotOperations[version.id] == nil
        else { throw SyncFault.historyChanged }
        snapshotOperations[version.id] = operation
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

  func files(_ id: UUID?, matching path: String? = nil) async throws -> [SyncRevision] {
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
      try Task.checkCancellation()
      guard ids.insert(entry.id).inserted, names.insert(linkKey(path: entry.path)).inserted
      else { throw SyncFault.invalidResponse }
      guard (entry.lineage == nil) == (entry.replica == nil) else { throw SyncFault.invalidResponse }
      if let path, entry.path != path { continue }
      var file = SyncRevision(fileID: entry.id, path: entry.path, bytes: try await read(entry.parts))
      if let lineage = entry.lineage, let hashes = entry.replica {
        file.document = SyncDocument(lineage: lineage, state: try await read(hashes))
      }
      result.append(file)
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
      if (parts[hash] ?? 0) < reuseFrom {
        try await transport.stagePart(part)
        try await transport.push()
        try await refresh()
        guard (parts[hash] ?? 0) >= reuseFrom else { throw SyncFault.historyChanged }
      }
    }
    return hashes
  }

  mutating func publish(_ files: [SyncRevision], id: UUID, parent: UUID?, checkpoint: Bool = false)
    async throws
  {
    // Pull first in case an acknowledged part survived a lost response.
    try await refresh()
    guard history.last?.id == parent else { throw SyncFault.historyChanged }
    let start = indexed + 1
    if checkpoint { reuseFrom = start }
    var entries: [Entry] = []
    for file in files.sorted(by: { $0.path < $1.path }) {
      let hashes = try await upload(file.bytes)
      var entry = Entry(id: file.fileID, path: file.path, parts: hashes)
      if let document = file.document {
        entry.lineage = document.lineage
        entry.replica = try await upload(document.state)
      }
      entries.append(entry)
    }
    try await commit(entries, id: id, parent: parent, checkpointStart: checkpoint ? start : nil)
  }

  private func manifest(_ version: SyncVersion) async throws -> [Entry] {
    try JSONDecoder().decode([Entry].self, from: await read(version.manifest))
  }

  /// Advancing the local baseline is safe only if all other manifest entries
  /// are unchanged. A restore or ordinary snapshot ends the drawing session.
  func inkHead(from applied: UUID, file: UUID) async throws -> UUID {
    guard let index = history.firstIndex(where: { $0.id == applied }), let head = history.last,
      history.dropFirst(index + 1).allSatisfy({ $0.inkFile == file })
    else { throw SyncFault.historyChanged }
    if applied != head.id {
      let before = try await manifest(history[index]).filter { $0.id != file }
      let after = try await manifest(head).filter { $0.id != file }
      guard before == after else { throw SyncFault.historyChanged }
    }
    return head.id
  }

  mutating func publishInk(_ bytes: Data, file: UUID, parent: UUID) async throws -> UUID {
    guard let head = history.last, head.id == parent else { throw SyncFault.historyChanged }
    var entries = try await manifest(head)
    guard let i = entries.firstIndex(where: { $0.id == file }), entries[i].replica == nil else {
      throw SyncFault.historyChanged
    }
    let parts = try await upload(bytes)
    entries[i] = Entry(id: file, path: entries[i].path, parts: parts)
    let id = UUID()
    try await commit(entries, id: id, parent: parent, inkFile: file)
    return id
  }

  private mutating func commit(_ entries: [Entry], id: UUID, parent: UUID?,
    checkpointStart: Int? = nil, inkFile: UUID? = nil) async throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let hashes = try await upload(encoder.encode(entries))
    guard history.last?.id == parent else { throw SyncFault.historyChanged }
    try await transport.stagePart(nil)
    var version = SyncVersion(id: id, date: Date(), parent: parent, manifest: hashes)
    version.inkFile = inkFile
    if let start = checkpointStart {
      version.checkpoint = SyncVersion.Checkpoint(base: try await transport.operationID(at: start))
    }
    try await transport.publish(
      SyncRevision(fileID: id, path: ":snapshot", bytes: encoder.encode(version)),
      checkpoint: version.checkpoint?.base)
    try await refresh()
    guard history.last?.id == id else { throw SyncFault.historyChanged }
  }
}
