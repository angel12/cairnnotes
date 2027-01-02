import SwiftUI

@MainActor final class EditorSession: ObservableObject {
  lazy var view: CairnTextView = {
    let view = SourceEditor.makeSource()
    #if os(macOS)
      view.textStorage?.delegate = liveEdits
    #else
      view.textStorage.delegate = liveEdits
    #endif
    return view
  }()
  var noteURL: URL?
  let presentation = MarkdownPresentation()
  let context = EditorContext()
  var mode = EditorMode.formatted
  private var pendingStyle: Task<Void, Never>?

  struct SelectionCount: Equatable {
    let words: Int
    let characters: Int
  }
  @Published private(set) var selectionCount: SelectionCount?
  private(set) var pendingCount: Task<Void, Never>?
  private var countedRange: NSRange?
  private var countedRevision = 0

  // Ignore caret motion and styling-only redraws. A live edit can change the
  // selected words without moving either endpoint.
  private func updateSelectionCount(_ selection: NSRange?) {
    let range = selection.flatMap { $0.length > 0 && $0.location != NSNotFound ? $0 : nil }
    guard range != countedRange || (range != nil && countedRevision != liveEdits.revision) else {
      return
    }
    countedRange = range
    countedRevision = liveEdits.revision
    pendingCount?.cancel()
    pendingCount = Task { [weak self] in
      guard !Task.isCancelled else { return }
      self?.selectionCount = nil
      guard let range else { return }
      do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      guard let self, !self.liveComposing, self.liveSelection == range else { return }
      let text = self.liveText
      let result = await Task.detached(priority: .utility) { () -> SelectionCount? in
        guard let span = Range(range, in: text) else { return nil }
        let selected = String(text[span])
        return SelectionCount(words: NoteView.countWords(selected), characters: selected.count)
      }.value
      guard !Task.isCancelled else { return }
      self.selectionCount = result
    }
  }

  private var loadedRevision = -1

  private let liveEdits = LiveEdits()
  private var livePeers: [LivePeer] = []
  private var liveMarks: [String: LiveMark] = [:]
  private var liveSpans: [String: LiveHighlight] = [:]
  private var liveWatch: LiveWatch?
  private var liveLayoutQueued = false

  // Native typing owns the buffer between explicit loads. A delayed SwiftUI
  // redraw can still carry the pre-keystroke text and reset the insertion point.
  func consumeLoadRevision(_ revision: Int?) -> Bool {
    guard let revision else { return true }  // Read-only reference pane.
    guard revision > loadedRevision else { return false }
    loadedRevision = revision
    return true
  }

  /// Return in the editable preview is a single native edit. Keep composition,
  /// selections, undo and Source mode under the platform's normal handling.
  func continueList(at range: NSRange) -> Bool {
    guard mode == .formatted, view.isEditable, range.length == 0,
      range == liveSelection, !liveComposing, view.undoManager?.isUndoing != true,
      view.undoManager?.isRedoing != true
    else { return false }
    #if os(macOS)
      guard view.selectedRanges.count == 1 else { return false }
    #else
      guard !view.insertingLiteral else { return false }
    #endif
    guard let edit = ListContinuation.plan(liveText, caret: range.location) else { return false }
    if expandFolds(at: range) || expandFolds(at: edit.range) { return true }
    #if os(macOS)
      view.breakUndoCoalescing()
    #endif
    insert(edit.replacement, at: edit.range)
    #if os(macOS)
      view.breakUndoCoalescing()
    #endif
    return true
  }

  func refresh() {
    defer { layoutPeers() }
    pendingStyle?.cancel()
    pendingStyle = nil
    context.update(
      mode == .formatted && view.isEditable && !liveComposing ? liveSelection : nil,
      revision: liveEdits.revision, session: self)
    if liveComposing { return updateSelectionCount(nil) }
    #if os(macOS)
      guard let storage = view.textStorage else { return }
      let selection = view.window?.firstResponder === view ? view.selectedRange() : nil
      view.setAccessibilityLabel(mode.label)
    #else
      let storage = view.textStorage
      let selection = view.isFirstResponder ? view.selectedRange : nil
      view.accessibilityLabel = mode.label
    #endif
    updateSelectionCount(selection)
    if presentation.match != liveSelection { presentation.match = nil }
    // Coalesce rapid input on large notes. Only styling waits, never the text binding.
    if presentation.folds.isEmpty && storage.length > 32_000 && mode == .formatted
      && presentation.hasPendingEdit(storage.string)
    {
      pendingStyle = Task { [weak self, weak storage] in
        try? await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled, let self, let storage else { return }
        self.presentation.render(storage, mode: self.mode, selection: selection)
        self.layoutPeers()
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

      // AppKit otherwise shares the window's undo stack across both editors.
      private let history = UndoManager()
      func undoManager(for view: NSTextView) -> UndoManager? { history }

      private weak var observedUndo: UndoManager?
      private func observeUndo(_ manager: UndoManager?) {
        guard manager !== observedUndo else { return }
        let center = NotificationCenter.default
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
          if let old = observedUndo { center.removeObserver(self, name: name, object: old) }
          if let manager {
            center.addObserver(
              self, selector: #selector(historyChanged), name: name, object: manager)
          }
        }
        observedUndo = manager
      }

      // AppKit can undo an insertText replacement without sending textDidChange.
      // Only forward edits for this editor and only if the binding missed the change.
      @MainActor @objc private func historyChanged(_ event: Notification) {
        guard let manager = event.object as? UndoManager,
          manager === session.view.undoManager, session.view.delegate === self,
          session.view.isEditable, !session.liveComposing,
          !session.liveText.utf8.elementsEqual(text.wrappedValue.utf8)
        else { return }
        text.wrappedValue = session.liveText
        session.refresh()
      }
      func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
        if command == #selector(NSResponder.insertTab(_:)) {
          return session.indentLines(outdent: false, keyboard: true)
        }
        if command == #selector(NSResponder.insertBacktab(_:)) {
          return session.indentLines(outdent: true, keyboard: true)
        }
        return command == #selector(NSResponder.insertNewline(_:))
          && session.continueList(at: textView.selectedRange())
      }

      // A delete at a fold boundary first shows what it would remove.
      func textView(
        _ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?
      ) -> Bool {
        !session.expandFolds(at: range) || textView.undoManager?.isUndoing == true
          || textView.undoManager?.isRedoing == true
      }
      func textDidChange(_ notification: Notification) {
        guard let view = notification.object as? NSTextView else { return }
        // Uncommitted input-method text is not the user's text yet; it is staged on commit.
        guard !view.hasMarkedText() else { return session.refresh() }
        observeUndo(view.undoManager)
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
      // NSTextView does not register its edits against itself, so a targeted removal keeps them.
      view.undoManager?.removeAllActions()
      session.liveHistoryCleared()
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
      var lastSize: DynamicTypeSize?
      let text: Binding<String>
      let session: EditorSession
      init(_ text: Binding<String>, session: EditorSession) {
        self.text = text
        self.session = session
      }
      func textView(
        _ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String
      ) -> Bool {
        if text == "\n", session.continueList(at: range) { return false }
        return !session.expandFolds(at: range) || textView.undoManager?.isUndoing == true
          || textView.undoManager?.isRedoing == true
      }
      func textViewDidChange(_ view: UITextView) {
        // Uncommitted input-method text is not the user's text yet; it is staged on commit.
        guard view.markedTextRange == nil else { return session.refresh() }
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
      let size = context.environment.dynamicTypeSize
      if context.coordinator.lastSize != size {
        context.coordinator.lastSize = size
        session.presentation.invalidateFonts()
      }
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
      (view.textStorage.delegate as? LiveEdits)?.undoLimit = nil
      view.selectedRange = NSRange(location: min(caret, text.utf16.count), length: 0)
    }
  }
#endif

// MARK: - Live collaboration

extension EditorSession {
  /// Start of the local selection, in UTF-16 units.
  var liveCaret: Int { liveSelection.location }

  /// True while an input method holds marked text. Remote text is refused until it commits.
  var liveComposing: Bool {
    #if os(macOS)
      view.hasMarkedText()
    #else
      view.markedTextRange != nil
    #endif
  }

  /// Keep text an input method is still composing, as if the user had confirmed it, and
  /// report the buffer to the text delegate so it is staged. Used before leaving a note.
  func commitComposition() {
    guard liveComposing else { return }
    #if os(macOS)
      view.unmarkText()
      view.inputContext?.discardMarkedText()
      view.didChangeText()
    #else
      view.unmarkText()
      view.delegate?.textViewDidChange?(view)
    #endif
  }

  var liveSelection: NSRange {
    get {
      #if os(macOS)
        view.selectedRange()
      #else
        view.selectedRange
      #endif
    }
    set {
      let range = Self.clamp(newValue, to: liveLength)
      guard range != liveSelection else { return }
      #if os(macOS)
        view.setSelectedRange(range)
      #else
        view.selectedRange = range
      #endif
    }
  }

  /// Replaces the peers drawn over the note. An empty list removes every remote caret and
  /// selection. Nothing here touches the text storage, so styling and undo are unaffected.
  func showPeers(_ peers: [LivePeer]) {
    guard peers != livePeers else { return }
    livePeers = peers
    var stale = liveMarks
    for peer in peers {
      stale[peer.id] = nil
      if let mark = liveMarks[peer.id] {
        mark.name = peer.name
        liveSpans[peer.id]?.name = peer.name
      } else {
        let mark = LiveMark(name: peer.name)
        view.addSubview(mark)
        liveMarks[peer.id] = mark
      }
      if peer.length > 0 && liveSpans[peer.id] == nil {
        // Selections sit under every caret flag so a name is never tinted by another peer.
        let span = LiveHighlight(name: peer.name)
        #if os(macOS)
          view.addSubview(span, positioned: .below, relativeTo: view.subviews.first { $0 is LiveMark })
        #else
          if let lowest = view.subviews.first(where: { $0 is LiveMark }) {
            view.insertSubview(span, belowSubview: lowest)
          } else {
            view.addSubview(span)
          }
        #endif
        liveSpans[peer.id] = span
      }
    }
    for (id, mark) in stale {
      mark.removeFromSuperview()
      liveMarks[id] = nil
      liveSpans.removeValue(forKey: id)?.removeFromSuperview()
    }
    if peers.isEmpty {
      liveWatch = nil
    } else if liveWatch == nil {
      liveWatch = LiveWatch(view) { [weak self] in self?.queuePeerLayout() }
    }
    layoutPeers()
  }

  /// Moves the buffer to `text`, a merge that already contains every local edit, and puts the
  /// selection at `selection`. Only the differing span is replaced, so styling, scroll position
  /// and the undo history outside that span survive. Neither the text binding nor the text
  /// delegate hears about it. Returns false, changing nothing, while an input method is composing.
  @discardableResult
  func applyLiveText(_ text: String, selection: NSRange? = nil) -> Bool {
    guard !liveComposing else { return false }
    #if os(macOS)
      guard let storage = view.textStorage else { return false }
    #else
      let storage = view.textStorage
    #endif
    let old = Array(storage.string.utf16)
    let new = Array(text.utf16)
    let shared = min(old.count, new.count)
    var head = 0
    while head < shared && old[head] == new[head] { head += 1 }
    var tail = 0
    while tail < shared - head && old[old.count - 1 - tail] == new[new.count - 1 - tail] {
      tail += 1
    }
    // Never cut a surrogate pair in half.
    if head > 0 && UTF16.isLeadSurrogate(old[head - 1]) { head -= 1 }
    if tail > 0 && UTF16.isTrailSurrogate(old[old.count - tail]) { tail -= 1 }
    let range = NSRange(location: head, length: old.count - head - tail)
    let inserted = new.count - head - tail
    // Snapshot sync has no CRDT caret anchor. Map the existing selection
    // through the replacement while it still refers to the old buffer.
    let nextSelection = selection ?? {
      let current = liveSelection
      func mapped(_ offset: Int) -> Int {
        if offset < head { return offset }
        if offset >= NSMaxRange(range) { return offset + inserted - range.length }
        // Separate changes above and below the caret can enclose an intact
        // line. Follow that line when its location is unambiguous.
        let source = storage.string as NSString
        var start = 0, end = 0
        source.getLineStart(&start, end: nil, contentsEnd: &end,
          for: NSRange(location: offset, length: 0))
        if end > start {
          let line = source.substring(with: NSRange(location: start, length: end - start))
          let destination = text as NSString
          let first = destination.range(of: line, options: .literal)
          if first.location != NSNotFound,
            first == destination.range(of: line, options: [.backwards, .literal]) {
            return first.location + min(offset - start, first.length)
          }
        }
        return head + min(offset - head, inserted)
      }
      let start = mapped(current.location)
      return NSRange(location: start, length: max(0, mapped(NSMaxRange(current)) - start))
    }()
    var anchor: (offset: Int, top: CGFloat)?
    if range.length > 0 || inserted > 0 {
      if let offset = liveViewport?.lowerBound, let rect = liveRect(at: offset) {
        anchor = (offset, rect.minY - liveScrollY)
      }
      keepUndoValid(for: range)
      let replacement = String(decoding: new[head..<(head + inserted)], as: UTF16.self)
      liveEdits.remote = true
      #if os(macOS)
        // NSTextView would otherwise file the peer's edit under the local user's undo.
        let undo = view.undoManager
        undo?.disableUndoRegistration()
      #else
        view.inputDelegate?.textWillChange(view)
      #endif
      if let content = view.textLayoutManager?.textContentManager {
        content.performEditingTransaction {
          storage.replaceCharacters(in: range, with: replacement)
        }
      } else {
        storage.beginEditing()
        storage.replaceCharacters(in: range, with: replacement)
        storage.endEditing()
      }
      #if os(macOS)
        undo?.enableUndoRegistration()
        view.inputContext?.invalidateCharacterCoordinates()
      #else
        view.inputDelegate?.textDidChange(view)
      #endif
      liveEdits.remote = false
    }
    liveSelection = nextSelection
    refresh()
    if let anchor {
      // Hold the first visible line still when a peer edits above it.
      var moved = anchor.offset
      if moved >= NSMaxRange(range) && moved > range.location {
        moved += inserted - range.length
      } else if moved > range.location {
        moved = range.location
      }
      // Positions below an edit are estimates until the text between is laid out.
      if let layout = view.textLayoutManager, let content = layout.textContentManager,
        let start = content.location(content.documentRange.location, offsetBy: head),
        let end = content.location(
          start, offsetBy: min(max(inserted, moved - head), Self.liveLayoutSpan)),
        let edited = NSTextRange(location: start, end: end)
      {
        layout.ensureLayout(for: edited)
      }
      liveSettleLayout()
      for _ in 0..<2 {
        guard let rect = liveRect(at: moved) else { break }
        liveScroll(to: rect.minY - anchor.top)
      }
    }
    return true
  }

  /// The source editor dropped the undo history itself.
  func liveHistoryCleared() { liveEdits.undoLimit = nil }

  // Undo records hold absolute ranges. A remote edit past every local edit leaves them
  // valid; one before them would make undo rewrite the wrong text, so the history goes.
  private func keepUndoValid(for range: NSRange) {
    #if os(macOS)
      view.breakUndoCoalescing()
    #endif
    guard let undo = view.undoManager, undo.canUndo || undo.canRedo else {
      liveEdits.undoLimit = nil
      return
    }
    guard let limit = liveEdits.undoLimit, range.location < limit else { return }
    undo.removeAllActions()
    liveEdits.undoLimit = nil
  }

  /// Longest stretch of text laid out eagerly to pin the viewport after a remote edit.
  private static let liveLayoutSpan = 50_000

  static func clamp(_ range: NSRange, to length: Int) -> NSRange {
    let start = min(max(range.location, 0), length)
    return NSRange(location: start, length: min(max(range.length, 0), length - start))
  }

  var liveText: String {
    #if os(macOS)
      view.string
    #else
      view.text ?? ""
    #endif
  }

  var liveLength: Int {
    #if os(macOS)
      view.textStorage?.length ?? 0
    #else
      view.textStorage.length
    #endif
  }

  private var liveScrollY: CGFloat {
    #if os(macOS)
      view.visibleRect.minY
    #else
      view.contentOffset.y
    #endif
  }

  private func liveScroll(to y: CGFloat) {
    guard abs(y - liveScrollY) > 0.5 else { return }
    #if os(macOS)
      view.layoutSubtreeIfNeeded()
      let limit = max(0, view.frame.height - view.visibleRect.height)
      view.scroll(CGPoint(x: view.visibleRect.minX, y: min(max(0, y), limit)))
    #else
      view.layoutIfNeeded()
      let inset = view.adjustedContentInset
      let limit = max(-inset.top, view.contentSize.height - view.bounds.height + inset.bottom)
      view.setContentOffset(
        CGPoint(x: view.contentOffset.x, y: min(max(-inset.top, y), limit)), animated: false)
    #endif
  }

  /// UTF-16 offsets TextKit has laid out for the visible area.
  private var liveViewport: ClosedRange<Int>? {
    guard let layout = view.textLayoutManager, let content = layout.textContentManager,
      let range = layout.textViewportLayoutController.viewportRange
    else { return nil }
    let start = content.documentRange.location
    return content.offset(from: start, to: range.location)...content.offset(
      from: start, to: range.endLocation)
  }

  /// After an edit TextKit keeps stale positions until its next viewport pass. Run it now.
  private func liveSettleLayout() {
    #if os(macOS)
      view.textLayoutManager?.textViewportLayoutController.layoutViewport()
    #endif
  }

  /// Insertion-point rectangle for a UTF-16 offset, in the text view's coordinates.
  private func liveRect(at offset: Int) -> CGRect? {
    #if os(macOS)
      let origin = view.textContainerOrigin
      var rect: CGRect?
      if let layout = view.textLayoutManager, let content = layout.textContentManager,
        let location = content.location(content.documentRange.location, offsetBy: offset)
      {
        layout.enumerateTextSegments(
          in: NSTextRange(location: location), type: .standard, options: .rangeNotRequired
        ) { _, frame, _, _ in
          rect = frame
          return false
        }
      }
      if let rect { return rect.offsetBy(dx: origin.x, dy: origin.y) }
      guard liveLength == 0, let font = view.font else { return nil }
      return CGRect(
        x: origin.x + (view.textContainer?.lineFragmentPadding ?? 0), y: origin.y, width: 0,
        height: ceil(font.ascender - font.descender + font.leading))
    #else
      guard let position = view.position(from: view.beginningOfDocument, offset: offset)
      else { return nil }
      let rect = view.caretRect(for: position)
      return rect.isNull || rect.isInfinite ? nil : rect
    #endif
  }

  /// Longest stretch of a remote selection measured beyond each edge of the viewport.
  private static let liveSpanMargin = 2_000

  /// The part of a peer's selection worth drawing: clamped to the note, cut down to the laid-out
  /// viewport so a whole-note selection stays cheap, and widened to whole characters so a peer on
  /// another platform can never split a surrogate pair or an emoji sequence.
  private func liveSpan(of peer: LivePeer, viewport: ClosedRange<Int>?) -> NSRange? {
    guard peer.length > 0 else { return nil }
    #if os(macOS)
      guard let storage = view.textStorage else { return nil }
    #else
      let storage = view.textStorage
    #endif
    let whole = Self.clamp(NSRange(location: peer.offset, length: peer.length), to: storage.length)
    var low = whole.location
    var high = NSMaxRange(whole)
    if let viewport {
      low = max(low, viewport.lowerBound - Self.liveSpanMargin)
      high = min(high, viewport.upperBound + Self.liveSpanMargin)
    } else {
      high = min(high, low + Self.liveLayoutSpan)
    }
    guard high > low else { return nil }
    return storage.mutableString.rangeOfComposedCharacterSequences(
      for: NSRange(location: low, length: high - low))
  }

  /// Selection blocks for a UTF-16 range, one per line, in the text view's coordinates.
  private func liveRects(in range: NSRange) -> [CGRect] {
    var rects: [CGRect] = []
    #if os(macOS)
      let origin = view.textContainerOrigin
      guard let layout = view.textLayoutManager, let content = layout.textContentManager,
        let start = content.location(content.documentRange.location, offsetBy: range.location),
        let end = content.location(start, offsetBy: range.length),
        let span = NSTextRange(location: start, end: end)
      else { return [] }
      layout.enumerateTextSegments(in: span, type: .selection, options: []) { _, frame, _, _ in
        rects.append(frame.offsetBy(dx: origin.x, dy: origin.y))
        return true
      }
    #else
      guard let start = view.position(from: view.beginningOfDocument, offset: range.location),
        let end = view.position(from: start, offset: range.length),
        let span = view.textRange(from: start, to: end)
      else { return [] }
      rects = view.selectionRects(for: span).map(\.rect)
    #endif
    let width = view.bounds.width
    return rects.compactMap { rect in
      guard !rect.isNull, !rect.isInfinite else { return nil }
      let left = max(rect.minX, 0)
      let right = min(rect.maxX, width)
      guard right - left > 0.5, rect.height > 0.5 else { return nil }
      return CGRect(x: left, y: rect.minY, width: right - left, height: rect.height)
    }
  }

  private func queuePeerLayout() {
    guard !liveLayoutQueued else { return }
    liveLayoutQueued = true
    Task { @MainActor [weak self] in
      self?.liveLayoutQueued = false
      self?.layoutPeers()
    }
  }

  fileprivate func layoutPeers() {
    guard !livePeers.isEmpty else { return }
    #if os(macOS)
      view.enclosingScrollView?.contentView.postsBoundsChangedNotifications = true
    #endif
    // Positions far outside the viewport are TextKit estimates; scrolling there lays the
    // text out and LiveWatch brings us back to correct them.
    liveSettleLayout()
    let length = liveLength
    let viewport = liveViewport
    for peer in livePeers {
      if let span = liveSpans[peer.id] {
        span.show(liveSpan(of: peer, viewport: viewport).map(liveRects(in:)) ?? [])
      }
      guard let mark = liveMarks[peer.id] else { continue }
      if let caret = liveRect(at: min(max(peer.offset, 0), length)) {
        mark.place(caret: caret, limit: view.bounds.width)
        mark.isHidden = false
      } else {
        mark.isHidden = true
      }
    }
  }
}

/// Tracks how far into the note the local undo history reaches.
final class LiveEdits: NSObject, NSTextStorageDelegate {
  /// Upper bound of every range an undo or redo record can touch; nil with no local edits.
  var undoLimit: Int?
  var remote = false
  private(set) var revision = 0

  #if os(macOS)
    typealias Actions = NSTextStorageEditActions
  #else
    typealias Actions = NSTextStorage.EditActions
  #endif

  func textStorage(
    _ textStorage: NSTextStorage, didProcessEditing editedMask: Actions, range editedRange: NSRange,
    changeInLength delta: Int
  ) {
    guard editedMask.contains(.editedCharacters) else { return }
    revision &+= 1
    guard !remote else { return }
    undoLimit = max(NSMaxRange(editedRange), (undoLimit ?? 0) + delta)
  }
}

/// Reports scrolling and resizing of the editor, which move or reveal remote carets.
private final class LiveWatch {
  private var tokens: [NSObjectProtocol] = []
  private var keys: [NSKeyValueObservation] = []

  @MainActor init(_ view: CairnTextView, changed: @escaping @MainActor @Sendable () -> Void) {
    #if os(macOS)
      let center = NotificationCenter.default
      view.postsFrameChangedNotifications = true
      tokens.append(
        center.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) {
          _ in MainActor.assumeIsolated { changed() }
        })
      tokens.append(
        center.addObserver(forName: NSView.boundsDidChangeNotification, object: nil, queue: .main) {
          [weak view] note in
          let clip = note.object as? NSClipView
          MainActor.assumeIsolated {
            if let view, clip?.documentView === view { changed() }
          }
        })
    #else
      keys = [
        view.observe(\.bounds) { _, _ in MainActor.assumeIsolated { changed() } },
        view.observe(\.contentSize) { _, _ in MainActor.assumeIsolated { changed() } },
        view.observe(\.contentOffset) { _, _ in MainActor.assumeIsolated { changed() } },
      ]
    #endif
  }

  deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
}

#if os(macOS)
  typealias LiveMarkBase = NSView
#else
  typealias LiveMarkBase = UIView
#endif

fileprivate extension LiveMarkBase {
  func redraw() {
    #if os(macOS)
      needsDisplay = true
    #else
      setNeedsDisplay()
    #endif
  }

  var drawingContext: CGContext? {
    #if os(macOS)
      NSGraphicsContext.current?.cgContext
    #else
      UIGraphicsGetCurrentContext()
    #endif
  }
}

/// One remote caret: a coloured bar with the peer's name on a flag above it.
final class LiveMark: LiveMarkBase {
  private static let font = EditorFont.systemFont(ofSize: 10, weight: .semibold)
  var name: String { didSet { if name != oldValue { restyle() } } }
  private var color = EditorColor.gray
  private var label = NSAttributedString()
  private var flag = CGSize.zero
  private var bar = CGRect.zero
  private var flagY: CGFloat = 0

  init(name: String) {
    self.name = name
    super.init(frame: .zero)
    #if os(iOS)
      isUserInteractionEnabled = false
      isOpaque = false
      contentMode = .redraw
    #endif
    restyle()
  }
  required init?(coder: NSCoder) { nil }

  #if os(macOS)
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  #endif

  /// The same name gets the same colour on every device, readable in light and dark.
  static func color(for name: String) -> EditorColor {
    var hash: UInt32 = 2_166_136_261
    for byte in name.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
    return EditorColor(
      hue: CGFloat(hash % 360) / 360, saturation: 0.82, brightness: 0.77, alpha: 1)
  }

  private func restyle() {
    color = Self.color(for: name)
    let short = name.count > 24 ? name.prefix(23) + "…" : name
    label = NSAttributedString(
      string: short, attributes: [.font: Self.font, .foregroundColor: EditorColor.white])
    let size = label.size()
    flag = CGSize(width: ceil(size.width) + 8, height: ceil(size.height) + 2)
    redraw()
  }

  /// `caret` is in the superview's coordinates. The flag stays inside `limit` at the right
  /// edge and drops below the caret when there is no room above it.
  func place(caret: CGRect, limit: CGFloat) {
    let height = max(caret.height, 12)
    let below = caret.minY < flag.height
    let x = max(0, min(caret.minX - 1, limit - flag.width - 2)).rounded()
    let inset = max(0, caret.minX - 1 - x)
    bar = CGRect(x: inset, y: below ? 0 : flag.height, width: 2, height: height)
    flagY = below ? height : 0
    let next = CGRect(
      x: x, y: (below ? caret.minY : caret.minY - flag.height).rounded(),
      width: max(flag.width, inset + 2), height: flag.height + height)
    if frame != next { frame = next }
    redraw()
  }

  override func draw(_ rect: CGRect) {
    guard let context = drawingContext else { return }
    context.setFillColor(color.cgColor)
    context.fill(bar)
    let pill = CGRect(x: 0, y: flagY, width: flag.width, height: flag.height)
    context.addPath(CGPath(roundedRect: pill, cornerWidth: 3, cornerHeight: 3, transform: nil))
    context.fillPath()
    label.draw(at: CGPoint(x: 4, y: flagY + 1))
  }
}

/// One remote selection: translucent blocks in the peer's colour over the text it covers. It is
/// drawn over the editor rather than written into the text, so it never reaches undo or the file.
final class LiveHighlight: LiveMarkBase {
  var name: String { didSet { if name != oldValue { redraw() } } }
  /// Covered blocks, one per line, in the superview's coordinates. Empty while hidden.
  private(set) var rects: [CGRect] = []

  init(name: String) {
    self.name = name
    super.init(frame: .zero)
    #if os(iOS)
      isUserInteractionEnabled = false
      isOpaque = false
      contentMode = .redraw
    #endif
    isHidden = true
  }
  required init?(coder: NSCoder) { nil }

  #if os(macOS)
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  #endif

  func show(_ next: [CGRect]) {
    guard next != rects else { return }
    rects = next
    isHidden = next.isEmpty
    guard let first = next.first else { return }
    let cover = next.dropFirst().reduce(first) { $0.union($1) }
    if frame != cover { frame = cover }
    redraw()
  }

  override func draw(_ rect: CGRect) {
    guard let context = drawingContext else { return }
    context.setFillColor(LiveMark.color(for: name).withAlphaComponent(0.28).cgColor)
    context.fill(rects.map { $0.offsetBy(dx: -frame.minX, dy: -frame.minY) })
  }
}
