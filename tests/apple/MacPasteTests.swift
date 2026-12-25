#if os(macOS)
  import AppKit
  import XCTest

  @testable import Cairn

  final class MacPasteTests: XCTestCase {
    @MainActor func testStandardPasteValidatesAndRoutesImages() {
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      let view = CairnTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
      view.imagePasteboard = board
      view.isRichText = false
      view.isEditable = true
      var received = [Data]()
      view.pasteImage = { received.append($0) }
      let item = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
      for type in [NSPasteboard.PasteboardType.png, .tiff] {
        let bytes = Data(type.rawValue.utf8)
        board.clearContents()
        XCTAssertFalse(view.canPasteImage)
        XCTAssertTrue(board.setData(bytes, forType: type))
        XCTAssertTrue(view.canPasteImage)
        XCTAssertTrue(view.validateMenuItem(item))
        view.paste(item)
        XCTAssertEqual(received, [bytes])
        received.removeAll()
        view.isEditable = false
        XCTAssertFalse(view.canPasteImage)
        XCTAssertFalse(view.validateMenuItem(item))
        view.paste(item)
        XCTAssertTrue(received.isEmpty)
        view.isEditable = true
      }
    }
  }
#endif
