// Typed projection. Vault writes restore opaque metadata through the Rust writer.
import CoreGraphics
import Foundation

enum InkError: LocalizedError {
  case invalid, unsupported, fidelity
  case stroke(String)
  case limit(String)
  var errorDescription: String? {
    switch self {
    case .invalid: "The drawing is invalid or exceeds the size limit."
    case .unsupported: "Unsupported drawing version or tool."
    case .fidelity: "The rendering comparison failed."
    case .limit(let reason): reason
    case .stroke(let reason): "Invalid stroke · " + reason
    }
  }
}

struct InkDocument: Codable, Equatable {
  var format = "cairn-ink-experiment-1"
  var pages: [Page]

  enum Paper: String, Codable, CaseIterable {
    case blank, narrowRuled, ruled, wideRuled, smallGraph, graph, largeGraph

    var spacing: CGFloat {
      switch self {
      case .blank: 0
      case .narrowRuled: 20
      case .ruled: 28
      case .wideRuled: 36
      case .smallGraph: 12
      case .graph: 20
      case .largeGraph: 32
      }
    }

    var isGraph: Bool { self == .smallGraph || self == .graph || self == .largeGraph }
  }

  struct Page: Codable, Equatable {
    var id: String
    var width, height: Double
    var strokes: [Stroke]
    var boxes: [Box]
    var pins: [Pin]
    var paperTemplate: Paper?
    var infiniteCanvas: Bool?
    var canvasLeft, canvasTop: Double?

    var bounds: CGRect {
      CGRect(x: canvasLeft ?? 0, y: canvasTop ?? 0, width: width, height: height)
    }

    static let standard = CGSize(width: 768, height: 1024)
    static let limit = 16384.0
    var isInfinite: Bool { infiniteCanvas == true }
    var editorBounds: CGRect {
      guard isInfinite else { return bounds }
      return CGRect(x: -Self.limit, y: -Self.limit, width: 2 * Self.limit, height: 2 * Self.limit)
    }
    var editorSize: CGSize { editorBounds.size }

    func clamped(_ point: CGPoint, size: CGSize = .zero) -> CGPoint {
      CGPoint(
        x: min(editorBounds.maxX - size.width, max(editorBounds.minX, point.x)),
        y: min(editorBounds.maxY - size.height, max(editorBounds.minY, point.y)))
    }
    var fitSize: CGSize {
      isInfinite ? Self.standard : CGSize(width: width, height: min(height, Self.standard.height))
    }
  }

  struct Box: Codable, Equatable {
    var id, text: String
    var markdown: Bool? = nil
    var x, y, width, height, fontSize: Double
  }

  struct Pin: Codable, Equatable {
    var id: String
    var x, y: Double
  }

  struct Stroke: Codable, Equatable {
    enum Tool: String, Codable { case pen, marker }
    var id: String
    var tool: Tool
    var rgba: [Double]
    var seed: UInt32
    var created: Double
    var transform: [Double]
    var mask: [Command]?
    var points: [Sample]
  }

  struct Sample: Codable, Equatable {
    var x, y, time, width, height, opacity, force, azimuth, altitude, secondaryScale: Double
  }

  enum Command: Codable, Equatable {
    case move(Double, Double)
    case line(Double, Double)
    case quad(Double, Double, Double, Double)
    case cubic(Double, Double, Double, Double, Double, Double)
    case close
  }

  static func markdownSources(_ bytes: Data) -> [String] {
    markdownBoxes(bytes).map(\.text)
  }

  static func markdownBoxes(_ bytes: Data) -> [Box] {
    // Vault scans and sync previews need only the text layer. Avoid building
    // PencilKit sample arrays for every drawing in the vault.
    struct Labels: Decodable {
      struct Sheet: Decodable { let boxes: [Box] }
      let format: String
      let pages: [Sheet]
    }
    guard bytes.count <= byteLimit, let doc = try? JSONDecoder().decode(Labels.self, from: bytes),
      doc.format == "cairn-ink-experiment-1"
    else { return [] }
    return doc.pages.flatMap { $0.boxes.filter { $0.markdown == true } }
  }

  static let byteLimit = 16 * 1024 * 1024

  // Upper bounds for the JSON projection, including escaped text and separators.
  // After an exact size check, charge only elements changed since that revision.
  func encodingBound(since previous: Self? = nil) -> Int {
    var size = previous == nil ? 128 : 0
    for (i, page) in pages.enumerated() {
      let old = previous.flatMap { $0.pages.indices.contains(i) ? $0.pages[i] : nil }
      if old?.id != page.id || old?.height != page.height || old?.width != page.width
        || old?.canvasLeft != page.canvasLeft || old?.canvasTop != page.canvasTop
        || old?.paperTemplate != page.paperTemplate || old?.infiniteCanvas != page.infiniteCanvas
      {
        size += 512
      }
      for (j, pin) in page.pins.enumerated() {
        if let old, old.pins.indices.contains(j), old.pins[j] == pin { continue }
        size += 256
      }
      for (j, box) in page.boxes.enumerated() {
        if let old, old.boxes.indices.contains(j), old.boxes[j] == box,
          old.boxes[j].text.utf8.elementsEqual(box.text.utf8)
        {
          continue
        }
        size += 512 + box.text.utf8.count * 6
      }
      for (j, stroke) in page.strokes.enumerated() {
        if let old, old.strokes.indices.contains(j), old.strokes[j] == stroke { continue }
        size += 1024 + 448 * stroke.points.count + 256 * (stroke.mask?.count ?? 0)
      }
    }
    return size
  }

  func encoded() throws -> Data {
    try validate()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(self)
    guard data.count <= Self.byteLimit else { throw InkError.invalid }
    return data
  }

  static func read(_ data: Data) throws -> Self {
    guard data.count <= byteLimit else { throw InkError.invalid }
    let result = try JSONDecoder().decode(Self.self, from: data)
    try result.validate()
    return result
  }

  func validate(previous: Self? = nil) throws {
    guard format == "cairn-ink-experiment-1" else { throw InkError.unsupported }
    var ids = Set<String>()
    func register(_ id: String) throws {
      guard !id.isEmpty, id.utf8.count <= 128,
        id.utf8.allSatisfy({
          (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            || $0 == 95
        }),
        ids.insert(id).inserted
      else {
        throw InkError.invalid
      }
    }
    guard (1...256).contains(pages.count) else { throw InkError.invalid }
    for (i, page) in pages.enumerated() {
      let prior = previous.flatMap { $0.pages.indices.contains(i) ? $0.pages[i] : nil }
      try register(page.id)
      let minimum = page.isInfinite ? -Page.limit : 0
      guard (minimum...0).contains(page.canvasLeft ?? 0),
        (minimum...0).contains(page.canvasTop ?? 0),
        page.width >= 1, page.height >= 1,
        (1...Page.limit).contains(page.bounds.maxX), (1...Page.limit).contains(page.bounds.maxY),
        page.strokes.count <= 10000, page.boxes.count <= 1024, page.pins.count <= 4096
      else { throw InkError.invalid }
      for pin in page.pins {
        try register(pin.id)
        guard (page.bounds.minX...page.bounds.maxX).contains(pin.x),
          (page.bounds.minY...page.bounds.maxY).contains(pin.y)
        else { throw InkError.invalid }
      }
      for box in page.boxes {
        guard box.text.utf8.count <= 65536 else {
          throw InkError.limit("Each text box can hold up to 65,536 UTF-8 bytes.")
        }
        try register(box.id)
        guard box.x >= page.bounds.minX, box.y >= page.bounds.minY, box.width > 0, box.height > 0,
          box.x + box.width <= page.bounds.maxX, box.y + box.height <= page.bounds.maxY,
          (1...512).contains(box.fontSize)
        else { throw InkError.invalid }
      }
      for (j, stroke) in page.strokes.enumerated() {
        try register(stroke.id)
        if let prior, prior.strokes.indices.contains(j), prior.strokes[j] == stroke { continue }
        guard stroke.rgba.count == 4, stroke.rgba.allSatisfy({ (0...1).contains($0) }),
          stroke.transform.count == 6, stroke.transform.allSatisfy({ abs($0) <= 65536 }),
          stroke.transform.prefix(4).allSatisfy({ abs($0) <= 64 }),
          abs(stroke.transform[0] * stroke.transform[3] - stroke.transform[1] * stroke.transform[2])
            >= 1e-8,
          abs(stroke.created) <= 1e11,
          (1...65536).contains(stroke.points.count), (stroke.mask?.count ?? 0) <= 65536
        else { throw InkError.stroke("Invalid color, transform or sample count.") }
        var started = false
        for command in stroke.mask ?? [] {
          let coordinates: [Double]
          switch command {
          case .move(let x, let y):
            started = true
            coordinates = [x, y]
          case .line(let x, let y): coordinates = [x, y]
          case .quad(let a, let b, let x, let y): coordinates = [a, b, x, y]
          case .cubic(let a, let b, let c, let d, let x, let y): coordinates = [a, b, c, d, x, y]
          case .close:
            guard started else { throw InkError.invalid }
            started = false
            continue
          }
          guard started, coordinates.allSatisfy({ abs($0) <= 65536 }) else {
            throw InkError.invalid
          }
        }
        var time = 0.0
        for p in stroke.points {
          guard p.time >= time, abs(p.x) <= 65536, abs(p.y) <= 65536,
            (0...1024).contains(p.width), (0...1024).contains(p.height),
            (0...2).contains(p.opacity), (0...64).contains(p.force),
            (0...64).contains(p.secondaryScale),
            p.time <= 86400, abs(p.azimuth) <= 16, abs(p.altitude) <= 16
          else { throw InkError.stroke("Invalid point geometry, timing or pressure.") }
          time = p.time
        }
      }
    }
  }
}
