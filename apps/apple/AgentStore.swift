#if os(macOS)
  import CryptoKit
  import Foundation

  struct AgentGrant: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let folder: String
    let device: UInt64
    let inode: UInt64
    let create: Bool
    let append: Bool
    var active: Bool

    func path(_ relative: String) -> String {
      folder.isEmpty ? relative : folder + "/" + relative
    }
  }

  struct AgentRequest: Codable, Identifiable {
    enum Operation: String, Codable { case create, append }
    enum Status: String, Codable { case pending, rejected, applying, applied, undoing, undone }
    let id: String
    let operation: Operation
    let path: String
    let text: String
    let revision: String?
    var status: Status?
    var resultHash: String?
    var updated: Date?
    var phase: Status { status ?? .pending }
  }

  struct AgentEntry: Identifiable {
    let grant: AgentGrant
    let request: AgentRequest
    let fingerprint: Data
    let date: Date
    var id: String { grant.id + "/" + request.id }
    var path: String { grant.path(request.path) }
  }

  /// Serialize local review across windows. MCP can only enqueue requests.
  /// The journal stores the exact suffix and both hashes, so undo needs no copy of the original.
  @MainActor struct AgentStore {
    let disk: VaultDisk
    private let fm = FileManager.default
    private var base: URL { disk.state.appending(path: "Agents") }
    private let limit = 4 * 1024 * 1024

    func directory(_ grant: AgentGrant) -> URL { base.appending(path: grant.id) }
    private func policy(_ grant: AgentGrant) -> URL {
      directory(grant).appending(path: "grant.json")
    }

    func scope(_ folder: String) throws -> URL {
      if folder.isEmpty { return disk.root }
      return try disk.file(folder).url
    }

    private func identity(_ folder: String) throws -> (UInt64, UInt64) {
      let attributes = try fm.attributesOfItem(atPath: scope(folder).path)
      guard attributes[.type] as? FileAttributeType == .typeDirectory,
        let device = attributes[.systemNumber] as? NSNumber,
        let inode = attributes[.systemFileNumber] as? NSNumber
      else { throw NoteError.unsafePath }
      return (device.uint64Value, inode.uint64Value)
    }

    @discardableResult
    func grant(name: String, folder: String, create: Bool, append: Bool) throws -> AgentGrant {
      let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { throw VaultIssue("Enter an agent name.") }
      let (device, inode) = try identity(folder)
      let grant = AgentGrant(
        id: UUID().uuidString, name: name, folder: folder, device: device,
        inode: inode, create: create, append: append, active: true)
      try fm.createDirectory(
        at: directory(grant), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      do {
        try JSONEncoder().encode(grant).write(to: policy(grant), options: .atomic)
      } catch {
        try? fm.removeItem(at: directory(grant))
        throw error
      }
      return grant
    }

    func revoke(_ grant: AgentGrant) throws {
      var current = try load(grant.id)
      current.active = false
      try JSONEncoder().encode(current).write(to: policy(grant), options: .atomic)
    }

    private func load(_ id: String) throws -> AgentGrant {
      guard UUID(uuidString: id) != nil else { throw NoteError.unsafePath }
      let url = base.appending(path: id).appending(path: "grant.json")
      let grant = try JSONDecoder().decode(AgentGrant.self, from: Data(contentsOf: url))
      guard grant.id == id else { throw NoteError.unsafePath }
      return grant
    }

    func grants(warnings: inout [String]) throws -> [AgentGrant] {
      guard fm.fileExists(atPath: base.path) else { return [] }
      return try fm.contentsOfDirectory(atPath: base.path)
        .filter { UUID(uuidString: $0) != nil }.compactMap { id in
          do { return try load(id) } catch {
            warnings.append("Unreadable grant \(id) · \(error.localizedDescription)")
            return nil
          }
        }.sorted { $0.name < $1.name }
    }

    // Incoming files are proposals only. Review decisions live outside the
    // directory shared with the CLI and take precedence after an interruption.
    func decisions(_ grant: AgentGrant) -> URL {
      disk.state.appending(path: "AgentDecisions").appending(path: grant.id)
    }

    private func entry(_ grant: AgentGrant, _ name: String) throws -> AgentEntry {
      let journal = decisions(grant).appending(path: name)
      let reviewed = fm.fileExists(atPath: journal.path)
      let file = reviewed ? journal : directory(grant).appending(path: name)
      let attrs = try fm.attributesOfItem(atPath: file.path)
      guard attrs[.type] as? FileAttributeType == .typeRegular,
        let size = attrs[.size] as? NSNumber, size.intValue < limit * 7
      else { throw NoteError.unsafePath }
      let data = try Data(contentsOf: file)
      let request = try JSONDecoder().decode(AgentRequest.self, from: data)
      guard UUID(uuidString: request.id) != nil, file.lastPathComponent == request.id + ".request"
      else { throw NoteError.unsafePath }
      guard
        reviewed
          ? request.status != nil
          : request.status == nil && request.updated == nil && request.resultHash == nil
      else { throw VaultIssue("Unexpected review state in request.") }
      return AgentEntry(
        grant: grant, request: request, fingerprint: Data(SHA256.hash(data: data)),
        date: request.updated ?? attrs[.modificationDate] as? Date ?? .distantPast)
    }

    func history(_ grant: AgentGrant, warnings: inout [String]) throws -> [AgentEntry] {
      var names = Set(try fm.contentsOfDirectory(atPath: directory(grant).path))
      let journal = decisions(grant)
      if fm.fileExists(atPath: journal.path) {
        names.formUnion(try fm.contentsOfDirectory(atPath: journal.path))
      }
      return names.filter { $0.hasSuffix(".request") }.compactMap { name in
        do { return try entry(grant, name) } catch {
          warnings.append("Unreadable request \(name) · \(error.localizedDescription)")
          return nil
        }
      }.sorted { $0.date > $1.date }
    }

    private func hash(_ data: Data) -> String {
      SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    enum Decision { case approve, reject, undo, reconcile }

    func decide(_ reviewed: AgentEntry, _ decision: Decision) throws {
      let grant = try load(reviewed.grant.id)
      let name = reviewed.request.id + ".request"
      let current = try entry(grant, name)
      guard current.fingerprint == reviewed.fingerprint, grant == reviewed.grant else {
        throw VaultIssue("The request or grant changed. Refresh and review it again.")
      }
      var request = current.request
      func save(_ status: AgentRequest.Status) throws {
        let firstDecision = request.status == nil
        request.status = status
        request.updated = Date()
        let folder = decisions(grant)
        try fm.createDirectory(
          at: folder, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(request).write(to: folder.appending(path: name), options: .atomic)
        if firstDecision {
          _ = unlink(directory(grant).appending(path: name).path)
        }
      }
      if decision == .reject, request.phase == .pending {
        try save(.rejected)
        return
      }
      let path = current.path
      guard try identity(grant.folder) == (grant.device, grant.inode),
        request.path.lowercased().hasSuffix(".md"), !request.text.isEmpty,
        request.text.utf8.count <= limit, !request.path.contains(where: { $0.isNewline }),
        request.operation == .create ? grant.create : grant.append
      else { throw NoteError.unsafePath }
      let file = try disk.file(path)
      guard
        try fm.attributesOfItem(atPath: file.url.deletingLastPathComponent().path)[.type]
          as? FileAttributeType == .typeDirectory
      else { throw NoteError.unsafePath }
      var warnings: [String] = []
      let drafts = disk.drafts(warnings: &warnings)
      guard warnings.isEmpty,
        !drafts.contains(where: { linkKey(path: $0.path) == linkKey(path: path) })
      else {
        throw VaultIssue("Resolve draft recovery and save or discard edits before continuing.")
      }
      let suffix = Data(request.text.utf8)
      let exists = fm.fileExists(atPath: file.url.path)
      var bytes: Data?
      if exists {
        let attrs = try fm.attributesOfItem(atPath: file.url.path)
        guard (attrs[.referenceCount] as? NSNumber)?.intValue == 1,
          let size = attrs[.size] as? NSNumber, size.intValue <= limit
        else { throw NoteError.unsafePath }
        bytes = try file.read()
      }
      let digest = bytes.map(hash)
      switch (decision, request.phase) {
      case (.approve, .pending):
        guard grant.active else { throw VaultIssue("Agent access has been revoked.") }
        guard digest == request.revision, (bytes == nil) == (request.operation == .create)
        else { throw NoteError.changed }
        let after = (bytes ?? Data()) + suffix
        guard after.count <= limit, String(data: after, encoding: .utf8) != nil
        else { throw VaultIssue("Result must be UTF-8 Markdown up to 4 MiB.") }
        request.resultHash = hash(after)
        try save(.applying)
        do {
          if let bytes {
            try file.replace(after, expecting: bytes)
          } else {
            try disk.installNew(path, data: after)
          }
        } catch {
          try save(.pending)
          throw error
        }
        try save(.applied)
      case (.undo, .applied):
        guard let bytes, hash(bytes) == request.resultHash, bytes.suffix(suffix.count) == suffix
        else { throw NoteError.changed }
        let original = Data(bytes.dropLast(suffix.count))
        guard request.operation == .create ? original.isEmpty : hash(original) == request.revision
        else { throw NoteError.changed }
        try save(.undoing)
        do {
          if request.operation == .create {
            try disk.trash(path, expecting: bytes)
          } else {
            try file.replace(original, expecting: bytes)
          }
        } catch {
          try save(.applied)
          throw error
        }
        try save(.undone)
      case (.reconcile, .applying), (.reconcile, .undoing):
        // An interrupted transaction is never replayed automatically.
        if let digest, digest == request.resultHash {
          try save(.applied)
        } else if digest == request.revision {
          try save(request.phase == .applying ? .pending : .undone)
        } else {
          throw NoteError.changed
        }
      default: throw VaultIssue("This action is no longer available.")
      }
    }
  }
#endif
