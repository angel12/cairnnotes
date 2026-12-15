import SwiftUI
import UniformTypeIdentifiers

struct InkPDF: FileDocument {
  static var readableContentTypes: [UTType] { [.pdf] }
  let data: Data

  init(configuration: ReadConfiguration) throws {
    guard let bytes = configuration.file.regularFileContents else { throw InkError.invalid }
    data = bytes
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }

  @MainActor init(document: InkDocument, index: VaultIndex, path: String) async throws {
    let buffer = NSMutableData()
    guard let consumer = CGDataConsumer(data: buffer),
      let context = CGContext(consumer: consumer, mediaBox: nil, nil)
    else { throw InkError.invalid }
    for page in document.pages {
      try Task.checkCancellation()
      let bitmap = try await Task.detached(priority: .userInitiated) {
        try page.preview().image
      }.value
      var bounds = CGRect(origin: .zero, size: page.bounds.size)
      context.beginPDFPage(
        [
          kCGPDFContextMediaBox as String:
            Data(bytes: &bounds, count: MemoryLayout<CGRect>.size)
        ] as CFDictionary)
      context.setFillColor(gray: 1, alpha: 1)
      context.fill(bounds)
      if let paper = page.paperTemplate, paper != .blank {
        context.saveGState()
        context.translateBy(x: 0, y: page.height)
        context.scaleBy(x: 1, y: -1)
        context.setStrokeColor(InkDocument.Paper.guideColor)
        context.setLineWidth(0.75)
        context.addPath(paper.guides(in: page.bounds))
        context.strokePath()
        context.restoreGState()
      }
      context.draw(bitmap, in: bounds)
      for box in page.boxes {
        let text =
          box.markdown == true
          ? ReadingLine(box.text, index: index, path: path, includeNotes: true).text
          : AttributedString(box.text)
        let label = Text(text).font(.system(size: box.fontSize)).foregroundStyle(.black)
          .frame(width: box.width, height: box.height, alignment: .topLeading).clipped()
        ImageRenderer(content: label).render { _, draw in
          context.saveGState()
          context.translateBy(x: box.x - page.bounds.minX, y: page.bounds.maxY - box.y - box.height)
          draw(context)
          context.restoreGState()
        }
      }
      context.endPDFPage()
    }
    context.closePDF()
    data = buffer as Data
  }
}
