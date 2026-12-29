import CryptoKit
import Darwin
import Foundation

/// Use the directory's identity rather than its mount path. Include birth time
/// to avoid associating a reused inode with another vault's credentials.
enum SyncIdentity {
  static func account(_ root: URL) throws -> String {
    let canonical = root.resolvingSymlinksInPath().standardizedFileURL
    var metadata = stat()
    guard Darwin.lstat(canonical.path, &metadata) == 0 else { throw NoteError.unavailable }
    let volume = try canonical.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    let birth = metadata.st_birthtimespec
    let identity: String
    if let volume, !volume.isEmpty, metadata.st_ino != 0, birth.tv_sec > 0 {
      identity = "directory/\(volume)/\(metadata.st_ino)/\(birth.tv_sec)/\(birth.tv_nsec)"
    } else {
      let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
        .standardizedFileURL
      identity =
        canonical.pathComponents.starts(with: home.pathComponents)
        ? "container/"
          + canonical.pathComponents.dropFirst(home.pathComponents.count).joined(separator: "/")
        : "provider/" + canonical.path
    }
    return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}

/// A missing file alone is not consent to delete it remotely. Keep an
/// application-side record tied to the installed snapshot and the share.
/// Names are digested so no path or file content is written to this journal.
struct SyncFileAction: Codable, Sendable {
  let baseline: UUID
  let from: String
  let to: String?
  var nextBaseline: UUID? = nil

  struct Transition: Codable {
    let from: UUID
    let to: UUID
  }

  static func directory(root: URL, scope: String, pair: SyncPair, storage: URL? = nil) throws -> URL {
    let location =
      try storage
      ?? URL.applicationSupportDirectory.appending(path: "PrivateSync")
      .appending(path: SyncIdentity.account(root))
    return location.appending(path: digest(pair.server.absoluteString + "|" + scope))
  }

  static func digest(_ path: String) -> String {
    SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  static func record(in state: URL, from: String, to: String?) throws {
    // Read the upload marker first. If it has already been retired, the
    // baseline read below sees the committed revision.
    let transitionURL = state.appending(path: "upload-transition.json")
    let transition = try? JSONDecoder().decode(Transition.self, from: Data(contentsOf: transitionURL))
    let version = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: state.appending(path: "applied.json")))
    let item = Self(baseline: version, from: digest(from), to: to.map(digest),
      nextBaseline: transition?.from == version ? transition?.to : nil)
    try JSONEncoder().encode(item).write(to: state.appending(path: "action-" + item.from), options: .atomic)
  }

  /// Consent covers the disappearance that followed it, nothing later. Drop a
  /// record once its file is seen again at the old path (restored from Trash or
  /// recreated), once the baseline it was tied to is no longer installed (the
  /// sync that consumed it has advanced the baseline), or if it cannot be read.
  /// A missing record only ever means review, so pruning errs towards asking.
  /// A record written after `scanned`, when `local` was read, is newer than what
  /// that scan can say about its file, so it is kept for the next sync.
  static func prune(
    in state: URL, baseline: UUID?, local: [String: Data], scanned: Date = .distantFuture
  ) {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: state.path) else { return }
    let records = names.filter { $0.hasPrefix("action-") }
    guard !records.isEmpty else { return }
    let present = Set(local.keys.map(digest))
    for name in records {
      let url = state.appending(path: name)
      let written = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
      if let written, written >= scanned { continue }
      if let action = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url)),
        "action-" + action.from == name, !present.contains(action.from), let baseline,
        action.baseline == baseline || action.nextBaseline == baseline
      {
        continue
      }
      try? fm.removeItem(at: url)
    }
  }

  /// `inTrash` reports whether Cairn's Trash still holds a file whose scope-relative
  /// path has this digest. A trash record is honoured only while it does, so a note
  /// restored from Trash that later disappears for another reason needs review.
  static func read(
    in state: URL, baseline: UUID, base: [SyncRevision], local: [String: Data],
    inTrash: (String) -> Bool
  ) throws -> (Set<String>, [String: String]) {
    var trashed = Set<String>()
    var moved: [String: String] = [:]
    let missing = base.filter { local[$0.path] == nil }
    guard !missing.isEmpty else { return (trashed, moved) }
    let destinations = Dictionary(uniqueKeysWithValues: local.keys.map { (digest($0), $0) })
    for file in missing {
      var path = digest(file.path)
      var visited = Set<String>()
      while visited.insert(path).inserted {
        let url = state.appending(path: "action-" + path)
        guard FileManager.default.fileExists(atPath: url.path) else { break }
        let action = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard action.from == path, action.baseline == baseline || action.nextBaseline == baseline else { break }
        guard let next = action.to else {
          if inTrash(path) { trashed.insert(file.path) }
          break
        }
        if let destination = destinations[next] {
          moved[file.path] = destination
          break
        }
        path = next
      }
    }
    return (trashed, moved)
  }
}

struct SyncPair: Codable, Sendable, Equatable {
  let server: URL
  let share: String
  let token: String
  let key: Data
  let folderOnly: Bool?
  let owner: Bool?
  let memberID: String?
  let invitation: Bool?

  // Cache only the last role, never the token. The server still checks each upload.
  var roleKey: String {
    let identity = Data((server.absoluteString + "/" + share + "/" + token).utf8)
    return "cairn.role." + Data(SHA256.hash(data: identity)).base64EncodedString()
  }

  func validate() throws {
    guard share.utf8.count == 32, share.utf8.allSatisfy({ "0123456789abcdef".utf8.contains($0) }),
      token.utf8.count == 64, token.utf8.allSatisfy({ "0123456789abcdefABCDEF".utf8.contains($0) }),
      key.count == 32, server.host != nil, server.user == nil, server.password == nil,
      server.query == nil, server.fragment == nil, server.port != 0,
      server.scheme == "https" || (server.scheme == "http" && server.host == "127.0.0.1")
    else { throw SyncFault.invalidConfiguration }
  }

  init(code: String) throws {
    guard let data = Data(base64Encoded: code.trimmingCharacters(in: .whitespacesAndNewlines))
    else { throw SyncFault.invalidConfiguration }
    self = try JSONDecoder().decode(Self.self, from: data)
    try validate()
  }

  init(
    server: URL, share: String, token: String, key: Data, folderOnly: Bool? = nil,
    memberID: String? = nil, invitation: Bool? = nil
  ) {
    self.server = server
    self.share = share
    self.token = token
    self.key = key
    self.folderOnly = folderOnly
    self.memberID = memberID
    self.invitation = invitation
    owner = nil
  }
}

extension SyncFault: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .invalidConfiguration: "Check the pairing code. Use HTTPS or the local test server."
    case .invalidResponse: "The server returned an incompatible or incomplete revision."
    case .tooLarge: "This record exceeds the server limit."
    case .busy: "Another sync is in progress."
    case .historyChanged:
      "History changed. Preview again. If the server was restored, preserve local files and check the backup."
    case .http(426): "Update Cairn to sync with this checkpointed share."
    case .http(413): "The share or request is too large. Start a new share."
    case .http(507): "Storage is full. Check the share quota and server disk space."
    case .http(412): "Changes or permissions have moved ahead. Refresh and retry."
    case .http(401), .http(403): "Access denied. Check your device token and write permissions."
    case .http(let code): "Sync server returned HTTP \(code)."
    }
  }
}

/// A share is rooted at exactly one visible folder. A failed enumeration or a
/// placeholder aborts the whole preview instead of generating tombstones.
struct SyncFolder: Sendable {
  let vault: VaultDisk
  let disk: VaultDisk
  let folder: String
  private let identity: String

  init(root: URL, folder: String, expectedIdentity: String? = nil) throws {
    self.folder = folder
    vault = VaultDisk(root: root)
    let scoped = folder.isEmpty ? root : try vault.file(folder).url
    disk = VaultDisk(root: scoped)
    identity = try expectedIdentity ?? SyncIdentity.account(scoped)
    try validate()
  }

  func validate() throws {
    if !folder.isEmpty { _ = try vault.file(folder) }
    guard try SyncIdentity.account(disk.root) == identity else {
      throw VaultIssue("Shared folder changed. Verify the files before pairing again.")
    }
    let values = try URL(fileURLWithPath: disk.root.path).resourceValues(forKeys: [
      .isDirectoryKey, .isSymbolicLinkKey,
    ])
    guard values.isDirectory == true, values.isSymbolicLink != true else {
      throw NoteError.unsafePath
    }
  }

  /// Visible files by relative path. `skipped` names files that cannot sync because
  /// their name has a reserved character; they are left alone, never treated as missing.
  struct Inventory {
    var files: [String: Data] = [:]
    var skipped: [String] = []
  }

  func scan() throws -> [String: Data] { try inventory().files }

  func inventory(pollCache: PollReadCache? = nil) throws -> Inventory {
    try validate()
    // Prepare presenters once for this scope. The batch itself grants no
    // read access, so NoteFile still coordinates and validates each file.
    let coordinator = NSFileCoordinator()
    var error: NSError?
    var result: Result<Inventory, Error>?
    coordinator.prepare(
      forReadingItemsAt: [disk.root], options: [], writingItemsAt: [], options: [], error: &error
    ) { finish in
      defer { finish() }
      result = Result { try scanFiles(coordinator, pollCache: pollCache) }
    }
    if let error { throw error }
    guard let result else { throw NoteError.unavailable }
    try validate()
    return try result.get()
  }

  private func scanFiles(_ coordinator: NSFileCoordinator, pollCache: PollReadCache?) throws -> Inventory {
    let fm = FileManager.default
    let keys: Set<URLResourceKey> = [
      .isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .isHiddenKey,
      .ubiquitousItemDownloadingStatusKey,
    ]
    let canonical = disk.root.resolvingSymlinksInPath().standardizedFileURL
    var failure: Error?
    guard
      let items = fm.enumerator(
        at: canonical, includingPropertiesForKeys: Array(keys),
        options: [],
        errorHandler: { _, error in
          failure = error
          return false
        })
    else { throw NoteError.unavailable }
    var result = Inventory()
    let rootComponents = canonical.pathComponents
    var names = Set<String>()
    for case let url as URL in items {
      if url.lastPathComponent.hasPrefix(".") {
        if url.pathExtension == "icloud" { throw NoteError.unavailable }
        items.skipDescendants()
        continue
      }
      let info = try url.resourceValues(forKeys: keys)
      guard info.isSymbolicLink != true, info.ubiquitousItemDownloadingStatus != .notDownloaded
      else { throw NoteError.unavailable }
      if info.isHidden == true {
        items.skipDescendants()
        continue
      }
      if info.isDirectory == true { continue }
      guard info.isRegularFile == true else { throw NoteError.unsafePath }
      let components = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
      guard components.starts(with: rootComponents) else { throw NoteError.unsafePath }
      let path = url.pathComponents.suffix(components.count - rootComponents.count)
        .joined(separator: "/")
      guard VaultDisk.acceptsPath(path) else {
        result.skipped.append(path)
        continue
      }
      guard names.insert(linkKey(path: path)).inserted else {
        throw VaultIssue("Rename duplicate paths before syncing · " + path)
      }
      result.files[path] = try disk.file(path).read(coordinator: coordinator, pollCache: pollCache)
    }
    if let failure { throw failure }
    result.skipped.sort()
    return result
  }

  func checkDestinations(_ files: [SyncRevision]) throws {
    try validate()
    let targets = Set(files.map { linkKey(path: $0.path) })
    guard targets.count == files.count else {
      throw VaultIssue("Resolve duplicate filenames before syncing.")
    }
    for file in files {
      guard VaultDisk.acceptsPath(file.path) else {
        throw VaultIssue("Cannot write a reserved character or hidden folder · " + file.path)
      }
      let destination = try disk.file(file.path).url
      if FileManager.default.fileExists(atPath: destination.path) {
        let flags = try destination.resourceValues(forKeys: [.isDirectoryKey, .isHiddenKey])
        if flags.isDirectory == true || flags.isHidden == true {
          throw VaultIssue("Destination is a folder or hidden file · " + file.path)
        }
      }
      var parent = (file.path as NSString).deletingLastPathComponent
      while !parent.isEmpty {
        let ancestor = disk.root.appending(path: parent)
        if FileManager.default.fileExists(atPath: ancestor.path),
          try ancestor.resourceValues(forKeys: [.isHiddenKey]).isHidden == true
        {
          throw VaultIssue("Destination folder is hidden · " + parent)
        }
        if targets.contains(linkKey(path: parent)) {
          throw VaultIssue("A file and a folder have the same name · " + parent)
        }
        parent = (parent as NSString).deletingLastPathComponent
      }
    }
  }

  func checkRecordingDeletions(_ plan: SyncPlan, output: [String: Data]) throws {
    for path in plan.local.keys where output[path] == nil {
      try vault.requireNoRecording(folder.isEmpty ? path : folder + "/" + path)
    }
  }

  @discardableResult
  func install(
    _ plan: SyncPlan, automatic: Bool = false, openPath: String? = nil,
    beforeWrite: () throws -> Void = {}
  ) throws -> Bool {
    let output = plan.output
    guard try scan() == plan.local else {
      if automatic { return false }
      throw NoteError.changed
    }
    try checkDestinations(plan.result)
    try checkRecordingDeletions(plan, output: output)
    try beforeWrite()
    var wroteFiles = false
    var handled: String?
    do {
      // Compare the open note before any other writes so a racing autosave
      // can defer the whole install without leaving a partial transaction.
      if let openPath, let before = plan.local[openPath], before != output[openPath] {
        try validate()
        if let after = output[openPath] {
          try disk.file(openPath).replace(after, expecting: before)
        } else {
          try vault.trash(folder.isEmpty ? openPath : folder + "/" + openPath, expecting: before)
        }
        handled = openPath
        wroteFiles = true
      }
      // Retire old names before creating new ones, including case-only moves.
      for (path, bytes) in plan.local where path != handled && output[path] == nil {
        try validate()
        try vault.trash(folder.isEmpty ? path : folder + "/" + path, expecting: bytes)
        wroteFiles = true
      }
      for (path, bytes) in output where path != handled && plan.local[path] != bytes {
        try validate()
        if let before = plan.local[path] {
          try disk.file(path).replace(bytes, expecting: before)
        } else {
          try disk.installNew(path, data: bytes)
        }
        wroteFiles = true
      }
    } catch NoteError.changed where automatic && !wroteFiles {
      return false
    }
    // Every replacement checked its own original bytes. A later autosave is
    // the next local revision and must not invalidate a completed install.
    if !automatic, try scan() != output { throw NoteError.changed }
    return true
  }
}

struct SyncPreview: Sendable {
  let plan: SyncPlan
  let history: [SyncVersion]
  let queued: Int
  let notices: [String]
  let access: PrivateSync.Access?
  let needsBaseline: Bool
  let liveSafe: Bool
  var moves: [String: String] = [:]
  /// Files left out of this sync, see `SyncFolder.Inventory.skipped`.
  var skipped: [String] = []
  var canApply: Bool { access != .viewer || !plan.uploads }

  /// Names the files left out, without blocking the files that can sync.
  var skippedNotice: String? {
    guard let first = skipped.first else { return nil }
    let more = skipped.count > 1 ? " and \(skipped.count - 1) more" : ""
    return "Not synced · rename without \\ : < > | ? * · " + first + more
  }
}

/// Serialize full scans with local installs through publication of their rename
/// maps. The network poll has its own lifetime and never holds this reservation.
@MainActor final class VaultReservation {
  private static var queues: [String: [CheckedContinuation<Void, Never>]] = [:]
  private let account: String
  private var held = false

  init(_ account: String) { self.account = account }

  static func isHeld(_ account: String) -> Bool { queues[account] != nil }

  func acquire() async {
    if Self.queues[account] == nil {
      Self.queues[account] = []
    } else {
      await withCheckedContinuation { Self.queues[account, default: []].append($0) }
    }
    held = true
  }

  func release() {
    guard held else { return }
    held = false
    if Self.queues[account]?.isEmpty == false {
      Self.queues[account]?.removeFirst().resume()
    } else {
      Self.queues[account] = nil
    }
  }
}

actor VaultSync {
  private let privateVault: Bool
  private let roleKey: String
  private let folder: SyncFolder
  private let state: URL
  private let key: SymmetricKey
  private var archive: SyncArchive
  private var pollCache = PollReadCache()
  private let liveKey: SymmetricKey
  private let share: String
  // Each window owns a separate engine. Serialize the whole read/modify/write
  // operation across windows, including network suspension points.
  private func acquire() throws -> Int32 {
    let fd = Darwin.open(state.appending(path: "sync.lock").path, O_RDWR | O_CREAT, 0o600)
    guard fd >= 0 else { throw NoteError.unavailable }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      Darwin.close(fd)
      throw SyncFault.busy
    }
    return fd
  }

  static func connect(
    root: URL, scope: String, pair: SyncPair, storage: URL? = nil, expectedIdentity: String? = nil
  ) async throws
    -> VaultSync
  {
    if pair.folderOnly != true {
      return try VaultSync(
        root: root, scope: scope, pair: pair, storage: storage, expectedIdentity: expectedIdentity)
    }
    guard !scope.isEmpty, pair.invitation != true else { throw SyncFault.invalidConfiguration }
    let report = try await pair.membership()
    return try VaultSync(
      root: root, scope: scope, pair: pair, storage: storage, keys: pair.keys(report),
      expectedIdentity: expectedIdentity)
  }

  init(
    root: URL, scope: String, pair: SyncPair, storage: URL? = nil, keys: [Data] = [],
    expectedIdentity: String? = nil
  ) throws {
    guard pair.folderOnly != true || !scope.isEmpty else {
      throw VaultIssue("Select a dedicated folder for this invitation.")
    }
    guard (pair.folderOnly == true) == !keys.isEmpty else { throw SyncFault.invalidConfiguration }
    privateVault = pair.folderOnly != true && pair.invitation != true
    roleKey = pair.roleKey
    folder = try SyncFolder(root: root, folder: scope, expectedIdentity: expectedIdentity)
    let directory = try SyncFileAction.directory(root: root, scope: scope, pair: pair, storage: storage)
    key = SymmetricKey(data: keys.first ?? pair.key)
    share = pair.share
    liveKey = keys.last.map { SymmetricKey(data: $0) } ?? LiveHistory.privateKey(pair)
    let transport = try PrivateSync(
      root: directory, server: pair.server, share: pair.share,
      token: pair.token, key: key, keys: keys)
    archive = SyncArchive(transport)
    state = directory.appending(path: pair.share)
  }

  private var baseline: URL { state.appending(path: "applied.json") }
  private struct DeferredBase: Codable {
    let applied: UUID
    let published: UUID
    let files: [SyncRevision]
  }
  private var deferredBase: URL { state.appending(path: "deferred-base.bin") }
  private var journal: URL { state.appending(path: "pending.bin") }

  /// Anchor collaboration to an installed revision, never a pending restore.
  func liveBase(path: String) async throws -> (UUID, SyncRevision, URL)? {
    let lock = try acquire()
    defer { Darwin.close(lock) }
    try folder.validate()
    guard !hasPendingWork, FileManager.default.fileExists(atPath: baseline.path) else { return nil }
    let installed = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: baseline))
    try await archive.transport.checkOwnership()
    try await refresh()
    guard installed == archive.history.last?.id,
      let file = try await archive.files(installed, matching: path).first
    else { return nil }
    return (installed, file, state)
  }

  struct Drawing: Sendable {
    let path: String
    let file: UUID
    let version: UUID
    let bytes: Data
    let document: InkDocument
  }

  struct DrawingWriteFailure: LocalizedError {
    let cause: Error
    var errorDescription: String? { cause.localizedDescription }
  }

  // A remote commit is immutable. If installation fails, finish that exact
  // revision before considering any later edits or issuing another publish.
  private var pendingDrawing: (parent: UUID, drawing: Drawing)?
  // The drawing version this device's archive was current with after its
  // last join or exchange. An exchange clears it once it holds the lock, and
  // a missing value only costs a pull. A save from that version skips its
  // leading pull. If a peer committed meanwhile, the parts land out of
  // sequence and flush pulls and rejects the stale parent, or the conditional
  // publish fails. Either becomes busy, and the retry pulls first.
  private var drawingCurrent: UUID?
  typealias DrawingInstaller = @Sendable (Drawing, NoteFile, Data) throws -> Void

  private func drawingBase(path: String) throws -> (UUID, Data) {
    guard privateVault, path.lowercased().hasSuffix(".cairnink") else {
      throw VaultIssue("Draw together requires a drawing in a private vault.")
    }
    guard !hasPendingWork, !FileManager.default.fileExists(atPath: deferredBase.path) else {
      throw VaultIssue("A sync is unfinished on this device. Open Private sync and choose Preview changes.")
    }
    guard FileManager.default.fileExists(atPath: baseline.path) else {
      throw VaultIssue("Complete the first private sync on this device before drawing together.")
    }
    try folder.validate()
    let bytes = try folder.disk.file(path).read(limit: InkDocument.byteLimit)
    let installed = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: baseline))
    // A pending local move or trash belongs to its current baseline. Do not
    // advance past it while synchronizing just the open drawing.
    for url in try FileManager.default.contentsOfDirectory(at: state, includingPropertiesForKeys: nil)
      where url.lastPathComponent.hasPrefix("action-") {
      let action = try JSONDecoder().decode(SyncFileAction.self, from: Data(contentsOf: url))
      if action.baseline == installed || action.nextBaseline == installed {
        throw SyncFault.historyChanged
      }
    }
    return (installed, bytes)
  }

  func joinDrawing(path: String, bytes: Data) async throws -> Drawing {
    let lock = try acquire()
    defer { Darwin.close(lock) }
    let (installed, current) = try drawingBase(path: path)
    guard current == bytes else { throw NoteError.changed }
    try Task.checkCancellation()
    try await archive.transport.checkOwnership()
    try Task.checkCancellation()
    try await refresh()
    guard await archive.transport.access == .editor else { throw SyncFault.http(403) }
    guard let file = try await archive.files(installed, matching: path).first,
      file.bytes == bytes, file.document == nil
    else { throw VaultIssue("This drawing has local changes. Open Private sync and choose Preview changes.") }
    _ = try await archive.inkHead(from: installed, file: file.fileID)
    drawingCurrent = installed
    return Drawing(path: path, file: file.fileID, version: installed, bytes: bytes,
      document: try InkDocument.read(bytes))
  }

  /// Commit just this file against the latest compatible encrypted manifest.
  /// Nothing is installed until the server has accepted the conditional write.
  /// Pass `peerCommitted` when another participant announced a newer version.
  func exchangeDrawing(
    _ prior: Drawing, changes: InkContributions?, peerCommitted: Bool = false,
    install: DrawingInstaller? = nil
  ) async throws -> Drawing {
    let lock = try acquire()
    defer { Darwin.close(lock) }
    let caughtUp = await archive.isCurrent
    let known =
      caughtUp && drawingCurrent == prior.version && !peerCommitted && pendingDrawing == nil
    drawingCurrent = nil
    try await archive.transport.checkOwnership()
    if changes == nil || !known { try await refresh() }
    guard await archive.transport.access == .editor else { throw SyncFault.http(403) }
    guard !hasPendingWork else { throw SyncFault.historyChanged }
    if let pending = pendingDrawing {
      let next = pending.drawing
      guard pending.parent == prior.version, next.path == prior.path, next.file == prior.file,
        archive.history.contains(where: { $0.id == next.version })
      else { throw SyncFault.historyChanged }
      _ = try await archive.inkHead(from: prior.version, file: prior.file)
      let version: UUID
      let current: Data
      do {
        (version, current) = try drawingBase(path: prior.path)
      } catch where error is CocoaError || error is POSIXError {
        throw DrawingWriteFailure(cause: error)
      }
      guard current == prior.bytes || current == next.bytes else { throw NoteError.changed }
      guard version == prior.version || (version == next.version && current == next.bytes)
      else { throw SyncFault.historyChanged }
      return try installDrawing(next, parent: prior.version, replacing: current, install: install)
    }
    if changes == nil, archive.history.last?.id == prior.version {
      drawingCurrent = prior.version
      return prior
    }
    let (installed, current) = try drawingBase(path: prior.path)
    guard current == prior.bytes else { throw NoteError.changed }
    guard installed == prior.version else { throw SyncFault.historyChanged }
    let head = try await archive.inkHead(from: prior.version, file: prior.file)
    var bytes = prior.bytes
    var document = prior.document
    if head != prior.version {
      guard let remote = try await archive.files(head, matching: prior.path).first,
        remote.fileID == prior.file, remote.document == nil else { throw SyncFault.historyChanged }
      bytes = remote.bytes
      _ = try inspectInk(data: bytes)
      document = try InkDocument.read(bytes)
      var shape = document
      var previous = prior.document
      for i in shape.pages.indices { shape.pages[i].strokes = [] }
      for i in previous.pages.indices { previous.pages[i].strokes = [] }
      guard shape.pages.count == previous.pages.count else { throw SyncFault.historyChanged }
      for i in previous.pages.indices {
        previous.pages[i].includeCanvas(shape.pages[i].bounds)
      }
      guard shape == previous else { throw SyncFault.historyChanged }
    }
    var version = head
    if let changes {
      let next = try changes.applying(to: document)
      if next != document {
        bytes = try writeInk(original: bytes, edited: next.encoded())
        document = next
        try Task.checkCancellation()
        do {
          // A scene change must not interrupt the refresh after a successful
          // conditional publication. Only shield the commit and local handoff.
          let publication = Task { [archive, bytes] in
            var updated = archive
            let id = try await updated.publishInk(bytes, file: prior.file, parent: head)
            return (id, updated)
          }
          (version, archive) = try await publication.value
        } catch SyncFault.historyChanged {
          // Another client committed while we were uploading parts. Refresh
          // from the same installed base and replay our stroke IDs next time.
          throw SyncFault.busy
        } catch SyncFault.http(412) {
          throw SyncFault.busy
        }
      }
    }
    // Once published, finish the local install even if the editor went inactive.
    if version == head { try Task.checkCancellation() }
    let next = Drawing(
      path: prior.path, file: prior.file, version: version, bytes: bytes, document: document)
    let result = try installDrawing(
      next, parent: prior.version, replacing: prior.bytes, install: install)
    drawingCurrent = result.version
    return result
  }

  private func installDrawing(
    _ next: Drawing, parent: UUID, replacing bytes: Data, install: DrawingInstaller?
  ) throws -> Drawing {
    do {
      try folder.validate()
      if next.bytes != bytes {
        let file = try folder.disk.file(next.path)
        if let install {
          try install(next, file, bytes)
        } else {
          try file.replace(next.bytes, expecting: bytes)
        }
      }
      if next.version != parent {
        try JSONEncoder().encode(next.version).write(to: baseline, options: VaultDisk.privateWrite)
      }
      pendingDrawing = nil
      return next
    } catch where error is CocoaError || error is POSIXError {
      pendingDrawing = (parent, next)
      throw DrawingWriteFailure(cause: error)
    }
  }

  // Populated by the authenticated pull in liveBase, including on an empty response.
  var liveAccess: PrivateSync.Access? { get async { await archive.transport.access } }

  // Reconstruct snapshot-backed plans from authenticated history. Downloads
  // also need the original bytes of files they replace or delete.
  private struct PendingMarker: Codable {
    let snapshot: UUID
    let uploads: Bool
    let warnings: [String]
    let originals: [String: Data?]?
    // Optional for journals written before rename tracking.
    let moveIDs: [String: UUID]?
  }

  private func loadPlan(applied: UUID?, local: [String: Data]) async throws -> SyncPlan? {
    guard hasPendingWork else { return nil }
    let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: journal))
    let data = try AES.GCM.open(sealed, using: key)
    let decoder = JSONDecoder()
    guard let marker = try? decoder.decode(PendingMarker.self, from: data) else {
      // Mixed syncs, recovery copies and older clients retain full plans.
      return try decoder.decode(SyncPlan.self, from: data)
    }
    // A baseline-only download changed no files. A fresh preview can retry it.
    if !marker.uploads && marker.originals == nil {
      try FileManager.default.removeItem(at: journal)
      return nil
    }
    // Retire compact journals under the same lock as full plans. A missing
    // download target could mean a rollback, so keep it for manual review.
    let version = archive.history.first { $0.id == marker.snapshot }
    if marker.snapshot == applied || (marker.uploads && version == nil) {
      try FileManager.default.removeItem(at: journal)
      return nil
    }
    guard let version else { throw SyncFault.historyChanged }
    let files = try await archive.files(version.id, local: local)
    var original = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.bytes) })
    for (path, bytes) in marker.originals ?? [:] { original[path] = bytes }
    return SyncPlan(
      parent: marker.uploads ? version.parent : version.id, target: version.id,
      local: original, result: files, changes: [], warnings: marker.warnings, localIDs: marker.moveIDs)
  }

  private func record(_ plan: SyncPlan, writesFiles: Bool) throws {
    let data: Data
    if writesFiles && plan.downloadOriginals == nil {
      data = try JSONEncoder().encode(plan)
    } else {
      // Preserve the pre-install identity even if the download also replaces
      // the old name. Keep compact journals independent of unchanged files.
      var moveIDs: [String: UUID] = [:]
      if writesFiles, let ids = plan.localIDs {
        let destinations = Dictionary(uniqueKeysWithValues: plan.result.map { ($0.fileID, $0.path) })
        for (path, id) in ids {
          if let destination = destinations[id], destination != path { moveIDs[path] = id }
        }
      }
      data = try JSONEncoder().encode(
        PendingMarker(
          snapshot: plan.target, uploads: plan.uploads, warnings: plan.warnings,
          originals: writesFiles ? plan.downloadOriginals : nil, moveIDs: moveIDs.isEmpty ? nil : moveIDs))
    }
    guard let sealed = try AES.GCM.seal(data, using: key).combined else {
      throw SyncFault.invalidConfiguration
    }
    try sealed.write(to: journal, options: VaultDisk.privateWrite)
  }

  private func deferInstall(_ plan: SyncPlan) throws -> ApplyResult {
    if plan.uploads {
      // The server accepted our own edits. Compare the next disk scan with
      // the bytes we published from, retaining their IDs across app restarts.
      let applied = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: baseline))
      let files = try plan.local.map { path, bytes in
        guard let id = plan.localIDs?[path] else { throw SyncFault.invalidResponse }
        return SyncRevision(fileID: id, path: path, bytes: bytes)
      }
      let base = DeferredBase(applied: applied, published: plan.target, files: files)
      let sealed = try AES.GCM.seal(JSONEncoder().encode(base), using: key)
      guard let data = sealed.combined else { throw SyncFault.invalidConfiguration }
      try data.write(to: deferredBase, options: VaultDisk.privateWrite)
    }
    if hasPendingWork { try FileManager.default.removeItem(at: journal) }
    return .deferred
  }

  private func refresh() async throws {
    var updated = archive
    try await updated.refresh()
    archive = updated
  }

  var hasPendingWork: Bool {
    FileManager.default.fileExists(atPath: journal.path)
  }

  /// Keep both disk contents and downloaded history. The next preview will
  /// reconcile from the last fully installed snapshot.
  func discardPendingWork() async throws {
    let lock = try acquire()
    defer { Darwin.close(lock) }
    try await archive.transport.checkOwnership()
    try await archive.transport.stagePart(nil)
    if hasPendingWork { try FileManager.default.removeItem(at: journal) }
  }

  func preview(deleteMissing: Bool = false, coedit: Bool = false, automatic: Bool = false) async throws -> SyncPreview {
    let lock = try acquire()
    defer { Darwin.close(lock) }
    try await archive.transport.checkOwnership()
    let scanned = Date()
    if pollCache.expired || !automatic || hasPendingWork { pollCache = PollReadCache() }
    let inventory = try folder.inventory(pollCache: automatic && !hasPendingWork ? pollCache : nil)
    let local = inventory.files
    // The lock keeps the baseline fixed for the rest of the preview.
    let applied =
      FileManager.default.fileExists(atPath: baseline.path)
      ? try JSONDecoder().decode(UUID.self, from: Data(contentsOf: baseline)) : nil
    // Before the network, so a note restored while offline loses its consent.
    SyncFileAction.prune(in: state, baseline: applied, local: local, scanned: scanned)
    try await refresh()
    let access = await archive.transport.access
    UserDefaults.standard.set(access?.rawValue ?? "legacy", forKey: roleKey)
    let latest = archive.history.last?.id
    var pending = try await loadPlan(applied: applied, local: local)
    if let stale = pending,
      stale.isRetired(
        applied: applied, committed: archive.history.contains { $0.id == stale.target },
        current: local)
    {
      // Nothing was committed or installed. Leaving the journal would pin every
      // later automatic sync, and coediting, behind a manual review.
      try FileManager.default.removeItem(at: journal)
      pending = nil
    }
    var notices: [String] = []
    let plan: SyncPlan
    var safe = false
    var moves: [String: String] = [:]
    if let pending, archive.history.contains(where: { $0.id == pending.target }) {
      // A newer remote head must never be overwritten by an old recovery.
      // Keep the journal intact until the user explicitly discards it.
      guard latest == pending.target else {
        throw VaultIssue(
          "A newer revision exists. Back up local files, discard the pending sync and preview again."
        )
      }
      plan = pending.recovery(local)
      if let prior = archive.history.first(where: { $0.id == applied }) {
        moves = plan.moves(from: try await archive.paths(in: prior))
      }
      // A committed upload whose files already match it needs only the baseline.
      safe = applied != nil && plan.finishes(pending)
    } else {
      var base: [SyncRevision]
      if automatic, applied != nil, applied == latest, pending == nil {
        var updated = archive
        base = try await updated.pollFiles(local: local)
        archive = updated
      } else {
        base = try await archive.files(applied, local: local)
      }
      let remote = applied == latest ? base : try await archive.files(latest, local: local)
      // A skipped file must never look deleted. Only a file that was never synced
      // can be skipped; otherwise stop and name it.
      let unsyncable = Set(inventory.skipped.map { linkKey(path: $0) })
      if let synced = (base + remote).first(where: { unsyncable.contains(linkKey(path: $0.path)) }) {
        throw VaultIssue("Rename to sync · reserved character in a synced file · " + synced.path)
      }
      var deferred = false
      if FileManager.default.fileExists(atPath: deferredBase.path) {
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: deferredBase))
        let saved = try JSONDecoder().decode(DeferredBase.self, from: AES.GCM.open(box, using: key))
        if saved.applied == applied {
          guard archive.history.contains(where: { $0.id == saved.published }) else {
            throw SyncFault.historyChanged
          }
          base = saved.files
          deferred = true
        }
      }
      var history: LiveHistory?
      if coedit, !deferred, let applied, access == .editor {
        history = LiveHistory(share: share, key: liveKey, state: state, version: applied)
      }
      var actions: (Set<String>, [String: String]) = ([], [:])
      if automatic, access == .editor, let applied {
        let prefix = folder.folder.isEmpty ? "" : folder.folder + "/"
        var trash: Set<String>?
        actions = try SyncFileAction.read(in: state, baseline: applied, base: base, local: local) {
          // Cairn trashes into the vault's Trash; a folder can also hold its own.
          // An unreadable Trash grants no consent.
          if trash == nil {
            let vaultWide = ((try? folder.vault.trashed()) ?? []).filter { $0.path.hasPrefix(prefix) }
              .map { String($0.path.dropFirst(prefix.count)) }
            let scoped = prefix.isEmpty ? [] : ((try? folder.disk.trashed()) ?? []).map(\.path)
            trash = Set((vaultWide + scoped).map(SyncFileAction.digest))
          }
          return trash?.contains($0) == true
        }
      }
      plan = try SyncPlan.make(
        base: base, remote: remote, local: local, parent: latest,
        // A file renamed to a name that cannot sync looks deleted at its old path.
        // Never publish that as a deletion; ask for review instead.
        deleteMissing: deleteMissing && access != .viewer && inventory.skipped.isEmpty,
        history: history, trashed: actions.0, moved: actions.1)
      moves = plan.moves(from: base.lazy.map { ($0.fileID, $0.path) })
      let output = plan.output
      safe =
        applied != nil && !hasPendingWork && plan.warnings.isEmpty
        && (!plan.uploads || access == .editor)
        && (automatic || (base.allSatisfy { local[$0.path] != nil && output[$0.path] != nil }
          && remote.allSatisfy { output[$0.path] != nil }))
      if automatic, safe {
        let removals = plan.removals(moving: moves)
        if SyncPlan.exceedsAutomaticRemovalLimit(removals, of: plan.local.count) {
          safe = false
          notices.append("\(removals) files would move to Trash · more than automatic sync removes at once")
        }
      }
    }
    try folder.checkDestinations(plan.result)
    for file in plan.result {
      guard !folder.folder.isEmpty else { continue }
      let sources: [String]
      if file.path.lowercased().hasSuffix(".cairnink") {
        sources = InkDocument.markdownSources(file.bytes)
      } else if file.path.lowercased().hasSuffix(".md"),
        let text = String(data: file.bytes, encoding: .utf8)
      {
        sources = [text]
      } else {
        continue
      }
      for text in sources {
        for link in noteLinks(source: text) where link.embed {
          let target = link.target.components(separatedBy: "#")[0]
          let decoded = target.removingPercentEncoding ?? target
          let dest = folder.disk.root.appending(path: file.path).deletingLastPathComponent()
            .appending(path: decoded).standardizedFileURL
          if decoded.hasPrefix("/")
            || !dest.pathComponents.starts(
              with: folder.disk.root.standardizedFileURL.pathComponents)
          {
            notices.append("Check embed outside folder · " + file.path + " → " + target)
          }
        }
      }
    }
    return SyncPreview(
      plan: plan, history: archive.history, queued: await archive.transport.pending,
      notices: notices, access: access, needsBaseline: applied != latest,
      liveSafe: safe && notices.isEmpty, moves: moves, skipped: inventory.skipped)
  }

  enum ApplyResult { case installed, noLocalWrites, deferred }

  @discardableResult
  func apply(
    _ plan: SyncPlan, openPath: String? = nil, reservation: VaultReservation? = nil,
    beforeFinish: (@MainActor @Sendable () -> Void)? = nil,
    canInstallAutomatically: (@MainActor @Sendable () -> Bool)? = nil
  ) async throws -> ApplyResult {
    let lock = try acquire()
    defer { Darwin.close(lock) }
    try await archive.transport.checkOwnership()
    let output = plan.output
    let writesFiles = plan.local != output
    let transitionURL = state.appending(path: "upload-transition.json")
    let trackActions = canInstallAutomatically != nil && plan.uploads && !writesFiles
    if trackActions {
      let from = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: baseline))
      let transition = SyncFileAction.Transition(from: from, to: plan.target)
      try JSONEncoder().encode(transition).write(to: transitionURL, options: VaultDisk.privateWrite)
    }
    defer { if trackActions { try? FileManager.default.removeItem(at: transitionURL) } }
    // Downloads have no publication to guard. Validate the reviewed bytes once,
    // inside install, after the network and automatic-install checks complete.
    let journalAtInstall = writesFiles && plan.downloadOriginals != nil && !hasPendingWork
    if !journalAtInstall, try folder.scan() != plan.local { throw NoteError.changed }
    try await refresh()
    guard archive.history.last?.id == plan.parent else { throw SyncFault.historyChanged }
    // Recheck the journal against the refreshed history before replacing it.
    if canInstallAutomatically != nil, hasPendingWork {
      let applied =
        FileManager.default.fileExists(atPath: baseline.path)
        ? try JSONDecoder().decode(UUID.self, from: Data(contentsOf: baseline)) : nil
      if let pending = try await loadPlan(applied: applied, local: plan.local) {
        let committed = archive.history.contains { $0.id == pending.target }
        guard pending.isRetired(applied: applied, committed: committed, current: plan.local)
          || (applied != nil && plan.finishes(pending))
        else { throw VaultIssue("Review the interrupted sync in Private sync.") }
      }
    }
    // Refresh rechecks the role, including when the server has no new revisions.
    if plan.uploads, await archive.transport.access == .viewer { throw SyncFault.http(403) }
    try folder.validate()
    // A restore can publish deletions before local installation. Check again at
    // installation in case a recording started during the transfer.
    if writesFiles && !journalAtInstall { try folder.checkRecordingDeletions(plan, output: output) }
    // A retry that only advances the baseline must retain the installed
    // plan. A fresh baseline-only marker would discard its recovery evidence.
    let finishingInstall = !writesFiles && !plan.uploads && hasPendingWork
    if !journalAtInstall && !finishingInstall { try record(plan, writesFiles: writesFiles) }
    if plan.uploads {
      var updated = archive
      try await updated.publish(plan.result, id: plan.target, parent: plan.parent)
      archive = updated
    } else {
      try await archive.transport.stagePart(nil)
    }
    // The caller releases after recording the move map, including on error.
    if writesFiles { await reservation?.acquire() }
    if writesFiles, let canInstallAutomatically, !(await canInstallAutomatically()) {
      return try deferInstall(plan)
    }
    if writesFiles {
      let installed = try folder.install(
        plan, automatic: canInstallAutomatically != nil, openPath: openPath
      ) {
        if journalAtInstall { try record(plan, writesFiles: true) }
      }
      if !installed { return try deferInstall(plan) }
    } else if canInstallAutomatically == nil {
      // No install to guard. Manual sync still checks for changes during upload.
      try folder.checkDestinations(plan.result)
      guard try folder.scan() == plan.local else { throw NoteError.changed }
    } else {
      // The published snapshot describes the bytes captured at preview. An edit
      // saved during transfer is a new change relative to that snapshot.
      try folder.validate()
    }
    // Once the baseline is written, nothing records the renames for recovery.
    // An interrupted sync can repeat this step.
    await beforeFinish?()
    try JSONEncoder().encode(plan.target).write(to: baseline, options: VaultDisk.privateWrite)
    try FileManager.default.removeItem(at: journal)
    if FileManager.default.fileExists(atPath: deferredBase.path) {
      try FileManager.default.removeItem(at: deferredBase)
    }
    return writesFiles ? .installed : .noLocalWrites
  }

  func operation(for version: UUID) -> String? { archive.snapshotOperations[version] }

  /// Re-seal every referenced part so an administrator can retire the older prefix.
  /// No local file installation or deletion occurs here.
  func checkpoint() async throws -> (base: String, snapshot: String) {
    let lock = try acquire()
    defer { Darwin.close(lock) }
    try await archive.transport.checkOwnership()
    try await refresh()
    guard await archive.transport.supportsRetention else {
      throw VaultIssue("Update the server before creating a retention checkpoint.")
    }
    guard !hasPendingWork, await archive.transport.pending == 0,
      await archive.transport.access == .editor,
      let parent = archive.history.last?.id,
      try JSONDecoder().decode(UUID.self, from: Data(contentsOf: baseline)) == parent
    else { throw SyncFault.historyChanged }
    let files = try await archive.files(parent)
    guard try folder.scan() == Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.bytes) })
    else { throw NoteError.changed }
    let id = UUID()
    var updated = archive
    try await updated.publish(files, id: id, parent: parent, checkpoint: true)
    guard let base = updated.history.last?.checkpoint?.base,
      try await updated.files(id) == files.sorted(by: { $0.path < $1.path })
    else { throw SyncFault.historyChanged }
    archive = updated
    try JSONEncoder().encode(id).write(to: baseline, options: .atomic)
    return (base, await archive.transport.headID)
  }

  func restore(_ id: UUID) async throws -> SyncPlan {
    let lock = try acquire()
    defer { Darwin.close(lock) }
    try await archive.transport.checkOwnership()
    let local = try folder.scan()
    try await refresh()
    guard await archive.transport.access != .viewer else { throw SyncFault.http(403) }
    guard let current = archive.history.last?.id else { throw SyncFault.historyChanged }
    let head = try await archive.files(current)
    guard Dictionary(uniqueKeysWithValues: head.map { ($0.path, $0.bytes) }) == local
    else { throw VaultIssue("Sync current changes before restoring a revision.") }
    // Restores intentionally fork history. Reusing the old room would bring
    // back every edit made after the selected historical version.
    let files = try await archive.files(id).map { SyncRevision(fileID: $0.fileID, path: $0.path, bytes: $0.bytes) }
    try folder.checkDestinations(files)
    let output = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.bytes) })
    let changes = Set(local.keys).union(output.keys).sorted().compactMap { path -> String? in
      guard local[path] != output[path] else { return nil }
      return (output[path] == nil ? "Move to local Trash · " : "Restore · ") + path
    }
    return SyncPlan(
      parent: current, target: UUID(), local: local, result: files,
      changes: changes, warnings: ["Restore this snapshot across the share as a new revision."])
  }
}
