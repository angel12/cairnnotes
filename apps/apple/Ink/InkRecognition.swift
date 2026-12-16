import PencilKit
import SwiftUI
import Vision

extension InkDocument.Page {
  struct RecognitionTile {
    let core: CGRect
    let crop: CGRect
    // Vision returns normalized coordinates from the lower left. Give a
    // line to exactly one tile, based on its center in page coordinates.
    func owns(_ box: CGRect) -> Bool {
      let x = crop.minX + box.midX * crop.width
      let y = crop.minY + (1 - box.midY) * crop.height
      return x >= core.minX && x < core.maxX && y >= core.minY && y < core.maxY
    }
  }

  var recognitionTiles: [RecognitionTile] {
    var tiles: [RecognitionTile] = []
    for y in stride(from: bounds.minY, to: bounds.maxY, by: 1024) {
      for x in stride(from: bounds.minX, to: bounds.maxX, by: 1024) {
        let core = CGRect(x: x, y: y, width: 1024, height: 1024).intersection(bounds)
        tiles.append(
          RecognitionTile(core: core, crop: core.insetBy(dx: -128, dy: -128).intersection(bounds)))
      }
    }
    return tiles
  }

  func recognizeInk() throws -> String {
    guard !strokes.isEmpty else { return "" }
    let drawing = PKDrawing(strokes: try strokes.map { try $0.pencilStroke() })
    var lines: [String] = []
    let inkBounds = drawing.bounds
    for tile in recognitionTiles {
      try Task.checkCancellation()
      let rect = tile.crop
      guard inkBounds.intersects(rect) else { continue }
      try autoreleasepool {
        let image = try Self.bitmap(drawing, rect: rect, scale: 2)
        guard
          let context = CGContext(
            data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw InkError.invalid }
        let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(frame)
        context.draw(image, in: frame)
        guard let paper = context.makeImage() else { throw InkError.invalid }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: paper).perform([request])
        lines += (request.results ?? []).filter { tile.owns($0.boundingBox) }.compactMap {
          $0.topCandidates(1).first?.string
        }
      }
    }
    return lines.joined(separator: "\n")
  }
}

struct InkRecognition: View {
  let document: InkDocument
  let original: Data
  let root: URL
  let path: String
  @ObservedObject var library: Library
  @Environment(\.dismiss) private var dismiss
  @State private var result = ""
  @State private var running = true
  @State private var error: String?
  @State private var page = 0

  var body: some View {
    NavigationStack {
      VStack(alignment: .leading, spacing: 12) {
        Text(
          "Review the recognized text. Search uses it only on this device and only for this version of the drawing."
        )
        .font(.callout).foregroundStyle(.secondary)
        if running {
          ProgressView("Recognizing page \(page + 1) of \(document.pages.count)…")
        } else {
          TextEditor(text: $result).border(.secondary.opacity(0.25))
        }
        if let error { Text(error).foregroundStyle(.red) }
        Spacer()
        HStack {
          Button("Remove from search", role: .destructive) { save("") }
          Spacer()
          Button("Cancel") { dismiss() }
          Button("Add to search") { save(result) }
            .disabled(running || result.isEmpty).buttonStyle(.borderedProminent)
        }
      }.padding().navigationTitle("Recognize handwriting")
    }.frame(minWidth: 300, idealWidth: 520, minHeight: 320, idealHeight: 460)
      .task {
        do {
          var parts: [String] = []
          for (i, item) in document.pages.enumerated() {
            page = i
            let work = Task.detached(priority: .userInitiated) { try item.recognizeInk() }
            let text = try await withTaskCancellationHandler {
              try await work.value
            } onCancel: {
              work.cancel()
            }
            try Task.checkCancellation()
            if !text.isEmpty { parts.append(text) }
          }
          result = parts.joined(separator: "\n")
          if result.isEmpty {
            error = "No handwriting recognized. You can enter search terms manually."
          }
        } catch is CancellationError { return } catch { self.error = error.localizedDescription }
        running = false
      }
  }

  private func save(_ text: String) {
    do {
      let disk = VaultDisk(root: root)
      guard try disk.file(path).read(limit: InkDocument.byteLimit) == original else {
        throw NoteError.changed
      }
      try disk.storeRecognition(text, for: original)
      try disk.trackRecognition(path: path, digest: text.isEmpty ? nil : VaultDisk.digest(original))
      dismiss()
      library.open(root, select: path)
    } catch { self.error = error.localizedDescription }
  }
}
