import Foundation

@main struct ScanExperiment {
  static func main() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let body = Data(repeating: 65, count: 2048)
    for index in 1...10000 {
      let folder = dir.appending(path: "Folder-\((index-1)/100)")
      if index % 100 == 1 { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
      try body.write(to: folder.appending(path: "Note-\(index).md"))
      guard index == 1000 || index == 10000 else { continue }
      let clock = ContinuousClock()
      let start = clock.now
      let first = try scan(root: dir.path)
      let scanned = clock.now
      let second = try scan(root: dir.path)
      let repeated = clock.now
      let matches = second.filter { $0.localizedCaseInsensitiveContains("Note-999") }
      let searched = clock.now
      precondition(first.count == index && first == second && !matches.isEmpty)
      print(
        "\(index) files. Initial \(scanned-start), repeat \(repeated-scanned), filename search \(searched-repeated)"
      )
    }
  }
}
