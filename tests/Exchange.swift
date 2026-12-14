import Foundation

// One process per operation. No in-memory state survives a client restart.
@main struct Exchange {
  static func main() async throws {
    let args = CommandLine.arguments
    let root = URL(fileURLWithPath: args[1])
    let vault = root.appending(path: "Vault")
    let state = root.appending(path: "Welcome.yrs")
    let notes = try scan(root: vault.path)
    let names = notes.filter { ["Welcome.md", "Dawn.md"].contains($0) }
    precondition(names.count == 1)
    let name = names[0]
    let file = NoteFile(root: vault, url: vault.appending(path: name))
    let bytes = try file.read()
    let local = try edit(
      state: Data(contentsOf: state), body: String(decoding: bytes, as: UTF8.self), name: name)
    // Persist the exact local operations before sending anything.
    try local.bytes.write(to: state, options: .atomic)
    if args[2] == "checkpoint" {
      try Data().write(to: root.appending(path: "ready"))
      while true { try await Task.sleep(for: .seconds(60)) }
    }
    let result = try await SampleSync.exchange(local, server: URL(string: args[2])!)
    precondition(["Dawn.md", "Welcome.md"].contains(result.name))
    try file.replace(Data(result.body.utf8), expecting: bytes)
    if name != result.name {
      try FileManager.default.moveItem(at: file.url, to: vault.appending(path: result.name))
    }
    try result.bytes.write(to: state, options: .atomic)
    print("Replica size \(result.bytes.count) bytes, Markdown \(result.body.utf8.count) bytes")
  }
}
