import Foundation

/// Runs in separate processes so recovery cannot depend on view or memory state.
@main struct LocalProbe {
  static func main() throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let disk = VaultDisk(
      root: root, recoveryRoot: root.deletingLastPathComponent().appending(path: "Recovery"))
    let path = "Welcome.md"
    let file = try disk.file(path)
    let before = try file.read()
    if CommandLine.arguments[2] == "checkpoint" {
      let image = try disk.file("Flag.png").read()
      let name = "Image-" + UUID().uuidString + ".png"
      try disk.installNew(name, data: image)
      let embed = "![[" + name + "]]"
      let edited =
        String(decoding: before, as: UTF8.self) + "\nRecovered after restart\n\n" + embed + "\n"
      try disk.checkpoint(edited, path: path, original: before)
      try Data().write(to: root.deletingLastPathComponent().appending(path: "ready"))
      while true { Thread.sleep(forTimeInterval: 60) }
    }
    // Interrupted installs: only old, exact .cairn-<UUID> files outside hidden folders go.
    let fm = FileManager.default
    let stale = root.appending(path: "North/.cairn-" + UUID().uuidString)
    let fresh = root.appending(path: ".cairn-" + UUID().uuidString)
    let named = root.appending(path: ".cairn-notes")
    try fm.createDirectory(at: root.appending(path: ".hidden"), withIntermediateDirectories: true)
    let hidden = root.appending(path: ".hidden/.cairn-" + UUID().uuidString)
    for url in [stale, fresh, named, hidden] { try Data("partial".utf8).write(to: url) }
    let old = Date(timeIntervalSinceNow: -3 * 24 * 60 * 60)
    for url in [stale, named, hidden] {
      try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
    }
    precondition(disk.sweepTemporaries() == 1)
    precondition(!fm.fileExists(atPath: stale.path))
    precondition([fresh, named, hidden].allSatisfy { fm.fileExists(atPath: $0.path) })
    for url in [fresh, named, hidden] { try fm.removeItem(at: url) }
    try fm.removeItem(at: root.appending(path: ".hidden"))
    // A swapped-in directory is never removed recursively.
    let swapped = root.appending(path: ".cairn-" + UUID().uuidString)
    try fm.createDirectory(at: swapped, withIntermediateDirectories: false)
    try Data("keep".utf8).write(to: swapped.appending(path: "inside"))
    try fm.setAttributes([.modificationDate: old], ofItemAtPath: swapped.path)
    precondition(disk.sweepTemporaries() == 0 && fm.fileExists(atPath: swapped.path))
    try fm.removeItem(at: swapped)

    // An unreadable move journal (as when the device is locked) is retried, not archived.
    let journal = disk.recovery.appending(path: "move.json")
    try fm.createDirectory(at: disk.recovery, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: journal)
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: journal.path)
    var pending: [String] = []
    disk.finishMove(warnings: &pending)
    precondition(fm.fileExists(atPath: journal.path))
    precondition(pending.count == 1 && pending[0].hasPrefix("Move pending"))
    let archives = try fm.contentsOfDirectory(atPath: disk.recovery.path)
    precondition(!archives.contains { $0.hasSuffix(".unresolved") })
    try fm.removeItem(at: journal)
    disk.protectExistingState()

    var warnings: [String] = []
    let drafts = disk.drafts(warnings: &warnings)
    precondition(warnings.isEmpty)
    guard let draft = drafts.first, try disk.recover(draft) == path,
      draft.body.contains("Recovered after restart")
    else { throw NoteError.changed }
    try file.replace(Data(draft.body.utf8), expecting: before)
    try disk.clear(path)
    let renamed = "Routes/Base camp.md"
    let plan = try VaultIndex(disk).plan(from: "North/Camp.md", to: renamed)
    try disk.move(plan)
    try disk.trash(renamed)
    let trash = try disk.trashed()
    guard let entry = trash.first else { throw NoteError.changed }
    try disk.restore(entry)
    let index = try VaultIndex(disk)
    guard let links = index.links[path], links.first?.target == "Base camp#Map",
      index.backlinks(renamed) == [path], let last = links.last,
      let attachment = index.target(last, from: path),
      try disk.file(attachment).read() == disk.file("Flag.png").read()
    else { throw NoteError.changed }
    print("Recovered draft, renamed and restored a linked note, verified PNG bytes")
  }
}
