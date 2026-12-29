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
  private struct Index: Codable, Sendable {
    var parts: [Data: Int] = [:]
    var history: [SyncVersion] = []
    var snapshotOperations: [UUID: String] = [:]
    var reuseFrom = 1
    var operationNumbers: [String: Int] = [:]
  }

  private var cache = Index()
  // Memory only, scoped to this archive. Never retain file or replica bytes.
  private var pollManifest: (id: UUID, entries: [Entry])?
  private var indexed = 0
  var history: [SyncVersion] { cache.history }
  var snapshotOperations: [UUID: String] { cache.snapshotOperations }

  init(_ transport: PrivateSync) { self.transport = transport }

  mutating func refresh() async throws { try await refresh(pulling: true) }

  /// Whether every record in the local log is indexed. A refresh that fails
  /// partway can leave the log ahead of this index.
  var isCurrent: Bool { get async { indexed == (await transport.received) } }

  private mutating func refresh(pulling: Bool) async throws {
    let end = await transport.received
    if indexed == 0, end > 0, let data = await transport.loadIndex(at: end),
      let saved = try? JSONDecoder().decode(Index.self, from: data)
    {
      cache = saved
      indexed = end
    }
    let previous = indexed
    if indexed < end {
      let first = await transport.firstSequence
      if indexed == 0 { indexed = first - 1 }
      while indexed < end {
        try Task.checkCancellation()
        let (operation, item) = try await transport.record(at: indexed + 1)
        try index(operation, item, first: first)
      }
    }
    while pulling {
      let records = try await transport.pullRecords()
      guard !records.isEmpty else { break }
      let first = await transport.firstSequence
      if indexed == 0 { indexed = first - 1 }
      for record in records {
        try Task.checkCancellation()
        guard record.sequence == indexed + 1 else { throw SyncFault.historyChanged }
        try index(record.id, record.revision, first: first)
      }
    }
    // Only persist committed boundaries. An interrupted checkpoint may have
    // temporarily advanced reuseFrom while staging its replacement parts.
    if indexed != previous, let last = history.last,
      let operation = snapshotOperations[last.id], cache.operationNumbers[operation] == indexed,
      let data = try? JSONEncoder().encode(cache)
    {
      await transport.saveIndex(data, at: indexed)
    }
  }

  private mutating func index(_ operation: String, _ item: SyncRevision, first: Int) throws {
    cache.operationNumbers[operation] = indexed + 1
    switch item.path {
    case ":part":
      cache.parts[Data(SHA256.hash(data: item.bytes))] = indexed + 1
    case ":snapshot":
      let version = try JSONDecoder().decode(SyncVersion.self, from: item.bytes)
      let pruned = history.isEmpty && first > 1
      if let checkpoint = version.checkpoint {
        guard let base = cache.operationNumbers[checkpoint.base], base < indexed + 1,
          !pruned || base == first
        else { throw SyncFault.historyChanged }
        cache.reuseFrom = base
      } else if pruned {
        throw SyncFault.historyChanged
      }
      guard version.id == item.fileID, pruned || version.parent == history.last?.id,
        snapshotOperations[version.id] == nil
      else { throw SyncFault.historyChanged }
      cache.snapshotOperations[version.id] = operation
      cache.history.append(version)
      pollManifest = nil
    default: throw SyncFault.invalidResponse
    }
    indexed += 1
  }

  private func read(_ hashes: [Data]) async throws -> Data {
    var bytes = Data()
    for hash in hashes {
      guard let seq = cache.parts[hash] else { throw SyncFault.historyChanged }
      let part = try await transport.revision(at: seq)
      guard Data(SHA256.hash(data: part.bytes)) == hash else { throw SyncFault.historyChanged }
      bytes.append(part.bytes)
    }
    return bytes
  }

  private static let partSize = 384 * 1024

  /// The scan already holds these bytes. Use them only if every chunk matches
  /// the authenticated manifest, including the final chunk and file length.
  private func matches(_ bytes: Data, hashes: [Data]) throws -> Bool {
    var start = bytes.startIndex
    for hash in hashes {
      try Task.checkCancellation()
      guard start < bytes.endIndex, cache.parts[hash] != nil else { return false }
      let end = min(start + Self.partSize, bytes.endIndex)
      guard Data(SHA256.hash(data: bytes[start..<end])) == hash else { return false }
      start = end
    }
    return start == bytes.endIndex
  }

  // Journal recovery needs prior names, not the old attachment bytes.
  func paths(in version: SyncVersion) async throws -> [(UUID, String)] {
    try await manifest(version).map { ($0.id, $0.path) }
  }

  func files(_ id: UUID?, matching path: String? = nil, local: [String: Data] = [:])
    async throws -> [SyncRevision]
  {
    guard let id else { return [] }
    guard let version = history.first(where: { $0.id == id }) else {
      throw SyncFault.historyChanged
    }
    return try await materialize(manifest(version), matching: path, local: local)
  }

  /// Only for automatic checks whose installed baseline is still the head.
  /// Manual previews, restores and recovery always read the persisted manifest.
  mutating func pollFiles(local: [String: Data]) async throws -> [SyncRevision] {
    guard let head = history.last else { throw SyncFault.historyChanged }
    if let saved = pollManifest, saved.id == head.id {
      return try await materialize(saved.entries, matching: nil, local: local)
    }
    let bytes = try await read(head.manifest)
    let entries = try JSONDecoder().decode([Entry].self, from: bytes)
    let files = try await materialize(entries, matching: nil, local: local)
    if bytes.count <= 4 * 1024 * 1024 {
      pollManifest = (head.id, entries)
    }
    return files
  }

  private func materialize(_ entries: [Entry], matching path: String?, local: [String: Data])
    async throws -> [SyncRevision]
  {
    var result: [SyncRevision] = []
    var ids = Set<UUID>()
    var names = Set<String>()
    for entry in entries {
      try Task.checkCancellation()
      guard ids.insert(entry.id).inserted, names.insert(linkKey(path: entry.path)).inserted
      else { throw SyncFault.invalidResponse }
      guard (entry.lineage == nil) == (entry.replica == nil) else { throw SyncFault.invalidResponse }
      if let path, entry.path != path { continue }
      let bytes: Data
      if let scanned = local[entry.path], try matches(scanned, hashes: entry.parts) {
        bytes = scanned
      } else {
        bytes = try await read(entry.parts)
      }
      var file = SyncRevision(fileID: entry.id, path: entry.path, bytes: bytes)
      if let lineage = entry.lineage, let hashes = entry.replica {
        file.document = SyncDocument(lineage: lineage, state: try await read(hashes))
      }
      result.append(file)
    }
    return result
  }

  private struct UploadBatch {
    let limit: Int
    var items: [(hash: Data, bytes: Data)] = []
    var size = 0
  }

  private mutating func flush(_ batch: inout UploadBatch) async throws {
    guard !batch.items.isEmpty else { return }
    try Task.checkCancellation()
    if let ack = try await transport.pushParts(batch.items.map { $0.bytes }) {
      guard ack.first == indexed + 1, ack.ids.count == batch.items.count else {
        throw SyncFault.historyChanged
      }
      for (id, item) in zip(ack.ids, batch.items) {
        indexed += 1
        cache.operationNumbers[id] = indexed
        cache.parts[item.hash] = indexed
      }
    } else {
      try await refresh()
      guard batch.items.allSatisfy({ (cache.parts[$0.hash] ?? 0) >= cache.reuseFrom })
      else { throw SyncFault.historyChanged }
    }
    batch.items.removeAll(keepingCapacity: true)
    batch.size = 0
  }

  private mutating func upload(_ bytes: Data, batch: inout UploadBatch) async throws -> [Data] {
    let size = Self.partSize
    var hashes: [Data] = []
    for start in stride(from: 0, to: bytes.count, by: size) {
      try Task.checkCancellation()
      let part = bytes.subdata(in: start..<min(start + size, bytes.count))
      let hash = Data(SHA256.hash(data: part))
      hashes.append(hash)
      guard (cache.parts[hash] ?? 0) < cache.reuseFrom,
        !batch.items.contains(where: { $0.hash == hash }) else { continue }
      // Three full chunks leave space for base64, encryption and frame headers.
      if batch.items.count == batch.limit || batch.size + part.count > 3 * size {
        try await flush(&batch)
        if (cache.parts[hash] ?? 0) >= cache.reuseFrom { continue }
      }
      batch.items.append((hash, part))
      batch.size += part.count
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
    if checkpoint { cache.reuseFrom = start }
    var batch = UploadBatch(limit: await transport.supportsPartBatches ? 64 : 1)
    var entries: [Entry] = []
    for file in files.sorted(by: { $0.path < $1.path }) {
      let hashes = try await upload(file.bytes, batch: &batch)
      var entry = Entry(id: file.fileID, path: file.path, parts: hashes)
      if let document = file.document {
        entry.lineage = document.lineage
        entry.replica = try await upload(document.state, batch: &batch)
      }
      entries.append(entry)
    }
    try await commit(entries, id: id, parent: parent, batch: &batch, checkpointStart: checkpoint ? start : nil)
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
    var batch = UploadBatch(limit: await transport.supportsPartBatches ? 64 : 1)
    let parts = try await upload(bytes, batch: &batch)
    entries[i] = Entry(id: file, path: entries[i].path, parts: parts)
    let id = UUID()
    try await commit(entries, id: id, parent: parent, batch: &batch, inkFile: file)
    return id
  }

  private mutating func commit(_ entries: [Entry], id: UUID, parent: UUID?,
    batch: inout UploadBatch, checkpointStart: Int? = nil, inkFile: UUID? = nil) async throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let hashes = try await upload(encoder.encode(entries), batch: &batch)
    try await flush(&batch)
    guard history.last?.id == parent else { throw SyncFault.historyChanged }
    // The conditional publish expects the transport's last record. A failed
    // refresh can leave this index behind it, and the parent would be stale.
    // An upload catches that in flush; this also covers a save with no new parts.
    guard await isCurrent else { throw SyncFault.historyChanged }
    try await transport.stagePart(nil)
    var version = SyncVersion(id: id, date: Date(), parent: parent, manifest: hashes)
    version.inkFile = inkFile
    if let start = checkpointStart {
      version.checkpoint = SyncVersion.Checkpoint(base: try await transport.operationID(at: start))
    }
    try await transport.publish(
      SyncRevision(fileID: id, path: ":snapshot", bytes: encoder.encode(version)),
      checkpoint: version.checkpoint?.base)
    // The transport logged our accepted record, so a drawing save indexes it
    // without a pull. Other commits still pull: the server records how far a
    // device has synced only when it pulls, and retention reads that record.
    try await refresh(pulling: inkFile == nil)
    guard history.last?.id == id else { throw SyncFault.historyChanged }
  }
}
