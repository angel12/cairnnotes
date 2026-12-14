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
      let embed = try disk.paste(image, beside: path)
      let edited =
        String(decoding: before, as: UTF8.self) + "\nRecovered after restart\n\n" + embed + "\n"
      try disk.checkpoint(edited, path: path, original: before)
      try Data().write(to: root.deletingLastPathComponent().appending(path: "ready"))
      while true { Thread.sleep(forTimeInterval: 60) }
    }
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
