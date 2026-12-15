import CryptoKit
import Foundation
import PencilKit

@main
enum InkProbe {
  // Model SyncArchive's fixed-size deduplication, excluding envelope and manifest overhead.
  static func changedBytes(from old: Data, to new: Data) -> Int {
    func parts(_ data: Data) -> [Data] {
      let size = 384 * 1024
      return stride(from: 0, to: data.count, by: size).map { data[$0..<min($0 + size, data.count)] }
    }
    var seen = Set(parts(old).map { SHA256.hash(data: $0) })
    return parts(new).reduce(0) { sum, part in
      sum + (seen.insert(SHA256.hash(data: part)).inserted ? part.count : 0)
    }
  }

  static func measure(_ label: String, _ encode: () throws -> Data) throws -> Data {
    let start = ContinuousClock.now
    let data = try encode()
    let url = URL(fileURLWithPath: "build/ink/\(label)")
    try data.write(to: url, options: .atomic)
    print("\(label): \(data.count) bytes, encode + atomic write \(start.duration(to:.now))")
    return data
  }

  static func benchmark() throws {
    let template = InkExperiment.drawing(count: 128).strokes[0]
    var strokes = (0..<128).map { row in
      PKStroke(
        ink: template.ink, path: template.path,
        transform: CGAffineTransform(translationX: 0, y: CGFloat(row * 12)), randomSeed: UInt32(row)
      )
    }
    let drawing = PKDrawing(strokes: strokes)
    var document = try InkExperiment.document(drawing)
    document.pages[0].height = 1650
    let portable = try measure("Dense.cairnink") { try document.encoded() }
    let native = try measure("Dense.drawing") { drawing.dataRepresentation() }
    let restored = try InkDocument.read(portable)
    guard restored == document else { throw InkError.fidelity }
    strokes[0].transform = CGAffineTransform(translationX: 12, y: 0)
    document.pages[0].strokes[0].transform[4] = 12
    let changed = try document.encoded()
    var edited = drawing
    edited.strokes = strokes
    print(
      "New chunk bytes after moving first stroke: JSON \(changedBytes(from:portable,to:changed)), native \(changedBytes(from:native,to:edited.dataRepresentation()))"
    )
  }

  static func main() {
    do {
      let example = try InkExperiment.run()
      try example.write(to: URL(fileURLWithPath: "build/ink/Example.cairnink"), options: .atomic)
      try benchmark()
    } catch {
      print("Ink probe failed: \(error)")
      exit(1)
    }
  }
}
