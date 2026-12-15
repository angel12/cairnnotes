#if os(macOS)
  import CryptoKit
  import Darwin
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

    /// The CLI's rule for names an agent may propose (`plain` in agent/src/lib.rs): no
    /// name starts or ends with whitespace or contains invisible characters, such as bidi
    /// controls. A variation selector may follow a visible non-ASCII character, and a
    /// zero-width joiner or non-joiner may sit between two such characters, as in emoji
    /// sequences and Indic or Persian text.
    var plainPath: Bool {
      path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { name in
        let scalars = Array(name.unicodeScalars)
        guard let first = scalars.first, let last = scalars.last,
          !first.properties.isWhitespace, !last.properties.isWhitespace
        else { return false }
        // Whether the scalar a mark at `i` attaches to, past any variation selectors,
        // is visible and outside ASCII.
        func base(_ i: Int) -> Bool {
          scalars[..<i].last { !$0.properties.isVariationSelector }.map(Self.joinable) ?? false
        }
        return scalars.indices.allSatisfy { i in
          let scalar = scalars[i]
          guard Self.invisible(scalar) else { return true }
          if scalar.properties.isVariationSelector { return base(i) }
          return (scalar == "\u{200C}" || scalar == "\u{200D}") && base(i)
            && i + 1 < scalars.count && Self.joinable(scalars[i + 1])
        }
      }
    }

    /// The path for review, with invisible characters and spaces written as escapes when
    /// the path breaks the rule, so a destination cannot be disguised.
    var shownPath: String {
      if plainPath { return path }
      var shown = ""
      for scalar in path.unicodeScalars {
        if Self.invisible(scalar) || scalar.properties.isWhitespace {
          shown += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
        } else {
          shown.unicodeScalars.append(scalar)
        }
      }
      return shown
    }

    private static func invisible(_ scalar: Unicode.Scalar) -> Bool {
      // Keep in step with `invisible` in agent/src/lib.rs.
      switch scalar.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator: return true
      default: break
      }
      return scalar.properties.isVariationSelector
        || [0x034F, 0x115F, 0x1160, 0x3164, 0xFFA0].contains(scalar.value)
    }

    private static func joinable(_ scalar: Unicode.Scalar) -> Bool {
      !scalar.isASCII && !invisible(scalar) && !scalar.properties.isWhitespace
    }
  }

  struct AgentEntry: Identifiable {
    let grant: AgentGrant
    let request: AgentRequest
    let fingerprint: Data
    let date: Date
    var id: String { grant.id + "/" + request.id }
    var path: String { grant.path(request.path) }
    /// The destination for display. Never use it to open a file.
    var shownPath: String { grant.path(request.shownPath) }
  }

  /// Serialize local review across windows. MCP can only enqueue requests.
  /// The journal stores the exact suffix and both hashes, so undo needs no copy of the original.
  @MainActor struct AgentStore {
    let disk: VaultDisk
    private let fm = FileManager.default
    private var base: URL { disk.state.appending(path: "Agents") }
    private let limit = 4 * 1024 * 1024

    func directory(_ grant: AgentGrant) -> URL { base.appending(path: grant.id) }
    private var policies: URL { disk.state.appending(path: "AgentGrants") }

    private func syncDirectory(_ url: URL) throws {
      let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
      guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
      defer { close(fd) }
      guard fsync(fd) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    // Flush the new contents before publishing them, then persist the rename.
    private func commit(_ value: some Encodable, to url: URL) throws {
      let parent = url.deletingLastPathComponent()
      let temp = parent.appending(path: "." + UUID().uuidString)
      try JSONEncoder().encode(value).write(to: temp, options: .withoutOverwriting)
      defer { try? fm.removeItem(at: temp) }
      let handle = try FileHandle(forWritingTo: temp)
      try handle.synchronize()
      try handle.close()
      guard rename(temp.path, url.path) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      try syncDirectory(parent)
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
        for folder in [policies, decisions(grant).deletingLastPathComponent(), decisions(grant)] {
          try fm.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
          try syncDirectory(folder.deletingLastPathComponent())
        }
        try commit(grant, to: policies.appending(path: grant.id))
      } catch {
        try? fm.removeItem(at: directory(grant))
        throw error
      }
      return grant
    }

    func revoke(_ grant: AgentGrant) throws {
      var current = try load(grant.id)
      current.active = false
      try commit(current, to: policies.appending(path: grant.id))
    }

    private func load(_ id: String) throws -> AgentGrant {
      guard UUID(uuidString: id) != nil else { throw NoteError.unsafePath }
      let url = policies.appending(path: id)
      let grant = try JSONDecoder().decode(AgentGrant.self, from: Data(contentsOf: url))
      guard grant.id == id else { throw NoteError.unsafePath }
      return grant
    }

    func grants(warnings: inout [String]) throws -> [AgentGrant] {
      let ids =
        try fm.fileExists(atPath: policies.path) ? fm.contentsOfDirectory(atPath: policies.path) : []
      if fm.fileExists(atPath: base.path) {
        do {
          let legacy = try Set(fm.contentsOfDirectory(atPath: base.path)).subtracting(ids)
          if legacy.contains(where: { UUID(uuidString: $0) != nil }) {
            warnings.append("Unrecognized agent inbox. Reissue older preview connections in AI Agents.")
          }
        } catch { warnings.append("Cannot list agent inboxes · " + error.localizedDescription) }
      }
      return ids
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

    private func entry(_ grant: AgentGrant, _ name: String, reviewed: Bool) throws -> AgentEntry {
      let journal = decisions(grant).appending(path: name)
      let file = reviewed ? journal : directory(grant).appending(path: name)
      let attrs = try fm.attributesOfItem(atPath: file.path)
      guard attrs[.type] as? FileAttributeType == .typeRegular,
        let size = attrs[.size] as? NSNumber, size.intValue < limit * 7
      else { throw NoteError.unsafePath }
      let data = try Data(contentsOf: file)
      let request = try JSONDecoder().decode(AgentRequest.self, from: data)
      // Use the CLI's canonical spelling so case aliases cannot shadow journal entries.
      guard UUID(uuidString: request.id)?.uuidString.lowercased() == request.id,
        file.lastPathComponent == request.id + ".request"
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
      func names(_ folder: URL, _ label: String) -> Set<String> {
        do {
          guard try fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory
          else { throw NoteError.unsafePath }
          return Set(try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".request") })
        } catch {
          warnings.append("Cannot read " + label + " · " + error.localizedDescription)
          return []
        }
      }
      let incoming = names(directory(grant), "proposal inbox")
      let journal = names(decisions(grant), "decision history")
      if !incoming.isDisjoint(with: journal) {
        warnings.append("Reviewed proposals remain in the inbox. Cairn uses the saved decisions.")
      }
      return incoming.union(journal).compactMap { name in
        do { return try entry(grant, name, reviewed: journal.contains(name)) } catch {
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
      // Never act on an inbox copy if the journal cannot be checked.
      guard try fm.attributesOfItem(atPath: decisions(grant).path)[.type] as? FileAttributeType == .typeDirectory
      else { throw VaultIssue("Restore the decision history before reviewing proposals.") }
      let journal = try fm.contentsOfDirectory(atPath: decisions(grant).path)
      let current = try entry(grant, name, reviewed: journal.contains(name))
      guard current.fingerprint == reviewed.fingerprint, grant == reviewed.grant else {
        throw VaultIssue("The request or grant changed. Refresh and review it again.")
      }
      var request = current.request
      func save(_ status: AgentRequest.Status) throws {
        let firstDecision = request.status == nil
        request.status = status
        request.updated = Date()
        let folder = decisions(grant)
        try commit(request, to: folder.appending(path: name))
        if firstDecision, unlink(directory(grant).appending(path: name).path) != 0, errno != ENOENT {
          NSLog("Cairn could not remove reviewed proposal %@ (errno %d)", name, errno)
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
        // Checked only on approval so earlier approvals can still be undone.
        guard request.plainPath else {
          throw VaultIssue("The path contains invisible characters or surrounding spaces. Reject it.")
        }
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
