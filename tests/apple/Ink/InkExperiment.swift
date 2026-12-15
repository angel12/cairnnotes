import PencilKit

#if canImport(Cairn)
  @testable import Cairn
#endif

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

enum InkExperiment {
  static func drawing(count: Int = 12) -> PKDrawing {
    func stroke(_ seed: UInt32, _ y: Double, marker: Bool, masked: Bool = false) -> PKStroke {
      let samples = (0..<count).map { i -> PKStrokePoint in
        let u = Double(i) / Double(count - 1)
        let force = 0.2 + 0.75 * u
        let width = marker ? 20.0 : 2 + 8 * force
        let point = CGPoint(x: 20 + 260 * u, y: y + (marker ? 0 : 15 * sin(6 * u)))
        return PKStrokePoint(
          location: point, timeOffset: Double(i) / 120,
          size: CGSize(width: width, height: width), opacity: 1, force: force,
          azimuth: u, altitude: 1.2 - u * 0.3, secondaryScale: 1)
      }
      let path = PKStrokePath(
        controlPoints: samples,
        creationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(seed)))
      let cut = CGMutablePath()
      cut.addRect(CGRect(x: 0, y: 0, width: 120, height: 200))
      cut.addRect(CGRect(x: 170, y: 0, width: 150, height: 200))
      let ink = PKInk(marker ? .marker : .pen, color: marker ? .orange : .blue)
      return PKStroke(
        ink: ink, path: path, transform: .identity,
        mask: masked ? InkPath(cgPath: cut) : nil, randomSeed: seed)
    }
    return PKDrawing(strokes: [
      stroke(1, 45, marker: false), stroke(2, 100, marker: true, masked: true),
      stroke(3, 113, marker: true),
    ])
  }

  static func document(_ drawing: PKDrawing) throws -> InkDocument {
    let strokes = try drawing.strokes.enumerated().map { i, stroke in
      try InkDocument.Stroke(stroke, id: "s\(i)")
    }
    return InkDocument(pages: [
      .init(
        id: "p1", width: 320, height: 200, strokes: strokes,
        boxes: [
          .init(
            id: "label", text: "Slope Δy / Δx", x: 20, y: 150, width: 190, height: 30, fontSize: 16)
        ],
        pins: [.init(id: "diagram", x: 100, y: 45)])
    ])
  }

  static func render(_ document: InkDocument) throws -> PKDrawing {
    PKDrawing(strokes: try document.pages[0].strokes.map { try $0.pencilStroke() })
  }

  static func pixels(_ drawing: PKDrawing) throws -> [UInt8] {
    let rect = CGRect(x: 0, y: 0, width: 320, height: 200)
    let image = drawing.image(from: rect, scale: 2)
    #if os(macOS)
      let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    #else
      let bitmap = image.cgImage
    #endif
    guard let bitmap, let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 640 * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
      let bytes = context.data
    else { throw InkError.fidelity }
    context.draw(bitmap, in: CGRect(x: 0, y: 0, width: 640, height: 400))
    return Array(
      UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: 640 * 400 * 4))
  }

  static func compare(_ reference: PKDrawing, _ candidate: PKDrawing) throws {
    let a = try pixels(reference)
    let b = try pixels(candidate)
    var changed = 0
    var total = 0
    for i in stride(from: 0, to: a.count, by: 4) {
      var peak = 0
      for j in i..<(i + 4) {
        let delta = abs(Int(a[j]) - Int(b[j]))
        total += delta
        peak = max(peak, delta)
      }
      if peak > 8 { changed += 1 }
    }
    let mean = Double(total) / Double(a.count)
    print(
      "Pixels with channel delta > 8: \(changed) / 256000, mean absolute channel error: \(mean)")
    guard changed <= 256, mean <= 0.1 else { throw InkError.fidelity }
  }

  static func run() throws -> Data {
    var native = drawing()
    var portable = try document(native)
    let example = try portable.encoded()
    for pass in 1...2 {
      let bytes = try portable.encoded()
      let restored = try InkDocument.read(bytes)
      guard restored == portable, try restored.encoded() == bytes else { throw InkError.fidelity }
      let page = restored.pages[0]
      let offset = pass == 1 ? 0.0 : 12.0
      guard page.strokes[0].transform[4] == offset, page.boxes[0].x == 20 + offset,
        page.pins[0].x == 100 + offset, page.strokes.map(\.id) == ["s0", "s1", "s2"]
      else { throw InkError.fidelity }
      let nativeBytes = native.dataRepresentation()
      native = try PKDrawing(data: nativeBytes)
      let rebuilt = try render(restored)
      print("Pass \(pass): JSON \(bytes.count) bytes, native ink \(nativeBytes.count) bytes")
      try compare(native, rebuilt)
      // Compare the masked stroke alone so the second marker cannot hide a filled gap.
      for drawing in [native, rebuilt] {
        let alpha = try pixels(PKDrawing(strokes: [drawing.strokes[1]]))
        func covered(_ x: Int) -> Bool {
          (0..<400).contains { alpha[($0 * 640 + x * 2) * 4 + 3] > 20 }
        }
        guard covered(80), !covered(145), covered(220) else { throw InkError.fidelity }
      }
      if pass == 1 {
        portable = restored
        var moved = rebuilt.strokes[0]
        moved.transform = CGAffineTransform(translationX: 12, y: 0)
        let original = restored.pages[0].strokes[0]
        portable.pages[0].strokes[0] = try InkDocument.Stroke(moved, id: original.id)
        portable.pages[0].pins[0].x += 12
        portable.pages[0].boxes[0].x += 12
        var strokes = native.strokes
        strokes[0].transform = CGAffineTransform(translationX: 12, y: 0)
        native = PKDrawing(strokes: strokes)
      }
    }
    return example
  }
}
