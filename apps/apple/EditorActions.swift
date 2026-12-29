import SwiftUI
import UniformTypeIdentifiers

private let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

#if os(macOS)
  final class CairnTextView: NSTextView {
    var pasteImage: ((Data) -> Void)?
    var activate: ((Int) -> Bool)?
    /// Keep lines at a comfortable reading length on wide windows.
    static let readableWidth: CGFloat = 720
    override func setFrameSize(_ newSize: NSSize) {
      super.setFrameSize(newSize)
      let side = max(28, (newSize.width - Self.readableWidth) / 2)
      if abs(textContainerInset.width - side) > 0.5 {
        textContainerInset = NSSize(width: side, height: 28)
      }
    }
    var imagePasteboard: NSPasteboard = .general

    var canPasteImage: Bool {
      isEditable && pasteImage != nil && imagePasteboard.availableType(from: [.png, .tiff]) != nil
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
      (menuItem.action == #selector(paste(_:)) && canPasteImage) || super.validateMenuItem(menuItem)
    }
    override func paste(_ sender: Any?) {
      guard isEditable else { return }
      if let pasteImage, let bytes = Self.clipboardImage(from: imagePasteboard) {
        pasteImage(bytes)
        return
      }
      super.paste(sender)
    }
    /// PNG or TIFF bytes. `pngData` converts them off the main actor (#121).
    static func clipboardImage(from board: NSPasteboard = .general) -> Data? {
      return board.data(forType: .png) ?? board.data(forType: .tiff)
    }
    nonisolated static func pngData(_ bytes: Data) -> Data? {
      if bytes.starts(with: pngSignature) { return bytes }
      return NSBitmapImageRep(data: bytes)?.representation(using: .png, properties: [:])
    }
    override func mouseDown(with event: NSEvent) {
      let point = convert(event.locationInWindow, from: nil)
      if event.clickCount == 1 && !event.modifierFlags.contains(.option)
        && activate?(characterIndexForInsertion(at: point)) == true
      {
        return
      }
      super.mouseDown(with: event)
    }
  }
#else
  final class CairnTextView: UITextView {
    var pasteImage: ((Data) -> Void)?
    var activate: ((Int) -> Bool)?
    static let readableWidth: CGFloat = 700
    override func layoutSubviews() {
      super.layoutSubviews()
      let side = max(16, (bounds.width - Self.readableWidth) / 2)
      if abs(textContainerInset.left - side) > 0.5 {
        textContainerInset = UIEdgeInsets(top: 20, left: side, bottom: 32, right: side)
      }
    }
    /// PNG bytes, or another image format that `pngData` converts off the main
    /// actor (#121).
    static func clipboardImage() -> Data? {
      let board = UIPasteboard.general
      if let png = board.data(forPasteboardType: "public.png") { return png }
      for type in board.types where UTType(type)?.conforms(to: .image) == true {
        if let bytes = board.data(forPasteboardType: type), UIImage(data: bytes) != nil {
          return bytes
        }
      }
      return board.image?.pngData()
    }
    nonisolated static func pngData(_ bytes: Data) -> Data? {
      if bytes.starts(with: pngSignature) { return bytes }
      return UIImage(data: bytes)?.pngData()
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
      if action == #selector(paste(_:)), isEditable, UIPasteboard.general.hasImages { return true }
      return super.canPerformAction(action, withSender: sender)
    }
    override func paste(_ sender: Any?) {
      if let pasteImage, UIPasteboard.general.hasImages, let bytes = Self.clipboardImage() {
        pasteImage(bytes)
        return
      }
      super.paste(sender)
    }
    @objc func hitNote(_ tap: UITapGestureRecognizer) {
      handleNoteTap(at: tap.location(in: self))
    }

    func handleNoteTap(at point: CGPoint) {
      let position = closestPosition(to: point)
      if let position, activate?(offset(from: beginningOfDocument, to: position)) == true {
        return
      }
      // Our tap recognizer can win over UIKit's selection gesture. An empty
      // document still needs keyboard focus even when hit testing finds no text.
      guard isEditable, !isFirstResponder else { return }
      if let position {
        selectedTextRange = textRange(from: position, to: position)
      }
      becomeFirstResponder()
    }
  }
#endif

extension EditorSession {
  func insert(_ text: String, at range: NSRange? = nil) {
    #if os(macOS)
      view.insertText(text, replacementRange: range ?? view.selectedRange())
    #else
      if let range { view.selectedRange = range }
      view.insertText(text)
    #endif
  }
  func reveal(_ fragment: String, in text: String) {
    let name = fragment.removingPercentEncoding ?? fragment
    if !name.hasPrefix("^") {
      if let heading = noteStructure(source: text).first(where: {
        $0.kind == .heading && $0.label.caseInsensitiveCompare(name) == .orderedSame
      }) {
        reveal(NSRange(location: Int(heading.start), length: Int(heading.body - heading.start)))
      }
      return
    }
    let ns = text as NSString
    var result: NSRange?
    ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byLines) {
      line, range, _, stop in
      guard let line else { return }
      if line.hasSuffix(name) {
        result = range
        stop.pointee = true
      }
    }
    if let result { reveal(result) }
  }
  func reveal(_ target: NSRange) {
    let result = Self.clamp(target, to: liveLength)
    expandFolds(at: result)
    #if os(macOS)
      view.setSelectedRange(result)
    #else
      view.selectedRange = result
    #endif
    view.scrollRangeToVisible(result)
  }
}

struct LocalImage: View {
  let disk: VaultDisk
  let path: String
  @State private var image: Image?
  var body: some View {
    Group {
      if let image {
        image.resizable().scaledToFit().accessibilityLabel(path)
      } else {
        Label(path, systemImage: "photo")
      }
    }.task(id: path) {
      let data = await Task.detached { [disk, path] in try? disk.file(path).read() }.value
      guard let data else { return }
      #if os(macOS)
        image = NSImage(data: data).map { Image(nsImage: $0) }
      #else
        image = UIImage(data: data).map { Image(uiImage: $0) }
      #endif
    }
  }
}

struct TableViewer: View {
  let tables: [[[String]]]
  @Environment(\.dismiss) var dismiss
  var body: some View {
    NavigationStack {
      ScrollView([.horizontal, .vertical]) {
        VStack(alignment: .leading, spacing: 22) {
          ForEach(tables.indices, id: \.self) { table in
            let rows = tables[table]
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
              ForEach(rows.indices, id: \.self) { row in
                GridRow {
                  ForEach(rows[row].indices, id: \.self) { column in
                    Text(verbatim: rows[row][column]).fontWeight(row == 0 ? .semibold : .regular)
                      .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                  }
                }.background(
                  row == 0
                    ? Color.teal.opacity(0.15)
                    : row.isMultiple(of: 2) ? Color.secondary.opacity(0.06) : Color.clear)
              }
            }.overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.25)))
          }
        }.padding().textSelection(.enabled)
      }
      .navigationTitle("Tables").toolbar { Button("Done") { dismiss() } }
    }.frame(minWidth: 300, minHeight: 300)
  }
}
