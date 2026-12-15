import SwiftUI

@MainActor final class EditorSession: ObservableObject {
  lazy var view = SourceEditor.makeSource()
  let presentation = MarkdownPresentation()
  var mode = EditorMode.formatted
  private var pendingStyle: Task<Void, Never>?

  private var loadedRevision = -1

  // Native typing owns the buffer between explicit loads. A delayed SwiftUI
  // redraw can still carry the pre-keystroke text and reset the insertion point.
  func consumeLoadRevision(_ revision: Int?) -> Bool {
    guard let revision else { return true }  // Read-only reference pane.
    guard revision > loadedRevision else { return false }
    loadedRevision = revision
    return true
  }

  func refresh() {
    pendingStyle?.cancel()
    pendingStyle = nil
    #if os(macOS)
      guard !view.hasMarkedText(), let storage = view.textStorage else { return }
      let selection = view.window?.firstResponder === view ? view.selectedRange() : nil
      view.setAccessibilityLabel(mode.label)
    #else
      guard view.markedTextRange == nil else { return }
      let storage = view.textStorage
      let selection = view.isFirstResponder ? view.selectedRange : nil
      view.accessibilityLabel = mode.label
    #endif
    // Coalesce rapid input on large notes. Only styling waits, never the text binding.
    if storage.length > 32_000 && mode == .formatted && presentation.hasPendingEdit(storage.string)
    {
      pendingStyle = Task { [weak self, weak storage] in
        try? await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled, let self, let storage else { return }
        self.presentation.render(storage, mode: self.mode, selection: selection)
      }
    } else {
      presentation.render(storage, mode: mode, selection: selection)
    }
  }
}

#if os(macOS)
  struct SourceEditor: NSViewRepresentable {
    @Binding var text: String
    let loadRevision: Int?
    var editable: Bool
    let session: EditorSession
    let mode: EditorMode

    final class Delegate: NSObject, NSTextViewDelegate {
      let text: Binding<String>
      let session: EditorSession
      init(_ text: Binding<String>, session: EditorSession) {
        self.text = text
        self.session = session
      }
      func textDidChange(_ notification: Notification) {
        guard let view = notification.object as? NSTextView else { return }
        text.wrappedValue = view.string
        session.refresh()
      }
      func textViewDidChangeSelection(_ notification: Notification) { session.refresh() }
      func textDidBeginEditing(_ notification: Notification) { session.refresh() }
      func textDidEndEditing(_ notification: Notification) { session.refresh() }
    }

    func makeCoordinator() -> Delegate { Delegate($text, session: session) }

    static func makeSource() -> CairnTextView {
      let view = CairnTextView(usingTextLayoutManager: true)
      view.isRichText = false
      view.allowsUndo = true
      view.isAutomaticQuoteSubstitutionEnabled = false
      view.isAutomaticDashSubstitutionEnabled = false
      view.isAutomaticTextReplacementEnabled = false
      view.font = .monospacedSystemFont(ofSize: 15, weight: .regular)
      view.autoresizingMask = [.width]
      view.insertionPointColor = .systemTeal
      view.isVerticallyResizable = true
      view.textContainer?.widthTracksTextView = true
      view.textContainerInset = NSSize(width: 28, height: 28)
      view.setAccessibilityLabel("Markdown source")
      return view
    }

    func makeNSView(context: Context) -> NSScrollView {
      let scroll = NSScrollView()
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      let view = session.view
      view.delegate = context.coordinator
      scroll.documentView = view
      return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
      guard let view = scroll.documentView as? NSTextView else { return }
      session.mode = mode
      defer { session.refresh() }
      if view.isEditable != editable { view.isEditable = editable }
      guard !view.hasMarkedText() else { return }
      guard session.consumeLoadRevision(loadRevision),
        !view.string.utf8.elementsEqual(text.utf8) else { return }
      let caret = view.selectedRange().location
      view.string = text
      view.setSelectedRange(NSRange(location: min(caret, view.string.utf16.count), length: 0))
      view.undoManager?.removeAllActions(withTarget: view)
    }
  }
#else
  struct SourceEditor: UIViewRepresentable {
    @Binding var text: String
    let loadRevision: Int?
    var editable: Bool
    let session: EditorSession
    let mode: EditorMode

    final class Delegate: NSObject, UITextViewDelegate {
      let text: Binding<String>
      let session: EditorSession
      init(_ text: Binding<String>, session: EditorSession) {
        self.text = text
        self.session = session
      }
      func textViewDidChange(_ view: UITextView) {
        text.wrappedValue = view.text
        session.refresh()
      }
      func textViewDidChangeSelection(_ view: UITextView) { session.refresh() }
      func textViewDidBeginEditing(_ view: UITextView) { session.refresh() }
      func textViewDidEndEditing(_ view: UITextView) { session.refresh() }
    }

    func makeCoordinator() -> Delegate { Delegate($text, session: session) }

    static func makeSource() -> CairnTextView {
      let view = CairnTextView(usingTextLayoutManager: true)
      view.font = UIFontMetrics.default.scaledFont(
        for: .monospacedSystemFont(ofSize: 16, weight: .regular))
      view.adjustsFontForContentSizeCategory = true
      let tap = UITapGestureRecognizer(target: view, action: #selector(CairnTextView.hitNote(_:)))
      tap.cancelsTouchesInView = false
      view.addGestureRecognizer(tap)
      view.smartQuotesType = .no
      view.smartDashesType = .no
      view.autocorrectionType = .no
      view.accessibilityLabel = "Markdown source"
      return view
    }
    func makeUIView(context: Context) -> UITextView {
      let view = session.view
      view.delegate = context.coordinator
      return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
      session.mode = mode
      defer { session.refresh() }
      if view.isEditable != editable { view.isEditable = editable }
      guard view.markedTextRange == nil else { return }
      guard session.consumeLoadRevision(loadRevision),
        !view.text.utf8.elementsEqual(text.utf8) else { return }
      Self.replaceExternalText(view, with: text)
    }

    static func replaceExternalText(_ view: UITextView, with text: String) {
      let caret = view.selectedRange.location
      view.text = text
      view.undoManager?.removeAllActions()
      view.selectedRange = NSRange(location: min(caret, text.utf16.count), length: 0)
    }
  }
#endif
