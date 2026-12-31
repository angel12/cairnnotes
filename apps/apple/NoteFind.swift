import SwiftUI

struct NoteMatches: Sendable {
  let source: String
  let ranges: [NSRange]

  // Nonisolated async work keeps long scans off the editor's main actor.
  static func scan(_ source: String, query: String, matchCase: Bool) async -> Self {
    Self(source, query: query, matchCase: matchCase)
  }

  init(_ source: String, query: String, matchCase: Bool) {
    self.source = source
    let text = source as NSString
    var found: [NSRange] = []
    var start = 0
    while !query.isEmpty && start < text.length {
      if Task.isCancelled { break }
      let range = text.range(
        of: query, options: matchCase ? [] : .caseInsensitive,
        range: NSRange(location: start, length: text.length - start))
      guard range.location != NSNotFound, range.length > 0 else { break }
      // Never select half a composed character or just the LF in CRLF.
      if text.rangeOfComposedCharacterSequences(for: range) == range { found.append(range) }
      start = NSMaxRange(range)
    }
    ranges = found
  }

  func index(from selection: NSRange, backwards: Bool) -> Int? {
    guard !ranges.isEmpty else { return nil }
    if backwards {
      return ranges.lastIndex { NSMaxRange($0) <= selection.location } ?? ranges.count - 1
    }
    return ranges.firstIndex { $0.location >= NSMaxRange(selection) } ?? 0
  }

  // Build a single native edit. Leave the prefix and suffix outside the undo record.
  @MainActor func replace(in editor: EditorSession, with replacement: String, all: Bool) -> Bool {
    guard editor.view.isEditable, !editor.liveComposing,
      source.utf8.elementsEqual(editor.liveText.utf8),
      let first = ranges.first, let last = ranges.last
    else { return false }
    let selection = editor.liveSelection
    guard all || ranges.contains(selection) else { return false }
    // Return undo and editing notifications to the note, away from the find field.
    #if os(macOS)
      guard editor.view.window?.makeFirstResponder(editor.view) == true else { return false }
      editor.view.breakUndoCoalescing()
    #else
      guard editor.view.becomeFirstResponder() else { return false }
    #endif
    if !all {
      editor.insert(replacement, at: selection)
      return true
    }
    let text = source as NSString
    let span = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
    var result = ""
    var cursor = first.location
    for range in ranges {
      result += text.substring(with: NSRange(location: cursor, length: range.location - cursor))
      result += replacement
      cursor = NSMaxRange(range)
    }
    editor.expandFolds(at: span)
    editor.liveSelection = span
    editor.insert(result)
    #if os(macOS)
      editor.view.breakUndoCoalescing()
    #endif
    return true
  }
}

// Swift String equality treats canonically equivalent spellings as equal,
// even when a replacement changed the native UTF-16 ranges.
private struct FindSource: Equatable {
  let text: String
  static func == (lhs: Self, rhs: Self) -> Bool { lhs.text.utf8.elementsEqual(rhs.text.utf8) }
}

extension EditorSession {
  func showMatch(_ range: NSRange?) {
    if let range { reveal(range) }
    presentation.match = range
    refresh()
    if let range { view.scrollRangeToVisible(range) }
  }
}

struct NoteFindBar: View {
  let editor: EditorSession
  let text: String
  let request: UUID
  let close: () -> Void

  @FocusState private var focused: Bool
  @State private var query = ""
  @State private var replacement = ""
  @State private var matchCase = false
  @State private var replacing = false
  @State private var matches: NoteMatches?
  @State private var current: Int?
  @State private var scannedText = ""
  @State private var scan: Task<Void, Never>?
  @State private var tooLarge = false

  private func move(backwards: Bool = false) {
    guard let matches, !editor.liveComposing,
      matches.source.utf8.elementsEqual(editor.liveText.utf8),
      let i = matches.index(from: editor.liveSelection, backwards: backwards)
    else { return }
    current = i
    editor.showMatch(matches.ranges[i])
  }

  private func replace(all: Bool) {
    guard let matches, !matches.ranges.isEmpty else { return }
    // A pasted replacement can expand a short note to gigabytes.
    if all && replacement.utf8.count > (16 * 1024 * 1024) / matches.ranges.count {
      tooLarge = true
      return
    }
    if matches.replace(in: editor, with: replacement, all: all) {
      refresh(select: !all)
    } else if !all {
      move()
    }
  }

  private func refresh(select: Bool) {
    scan?.cancel()
    editor.showMatch(nil)
    matches = nil
    current = nil
    guard !query.isEmpty, !editor.liveComposing else { return }
    let source = editor.liveText
    scannedText = source
    let selection = editor.liveSelection
    scan = Task { [query, matchCase] in
      let found = await NoteMatches.scan(source, query: query, matchCase: matchCase)
      guard !Task.isCancelled, source.utf8.elementsEqual(editor.liveText.utf8) else { return }
      matches = found
      guard select, !editor.liveComposing, selection == editor.liveSelection,
        let i = found.index(
          from: NSRange(location: selection.location, length: 0), backwards: false)
      else { return }
      current = i
      editor.showMatch(found.ranges[i])
    }
  }

  @ViewBuilder private func controls(_ count: Int) -> some View {
        if matches != nil {
          Text(current.map { "\($0 + 1)/\(count)" } ?? "\(count) matches")
            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    Button {
      matchCase.toggle()
    } label: {
      Label("Match case", systemImage: "textformat").touchTarget()
    }
          .foregroundStyle(matchCase ? Color.accentColor : .secondary)
          .accessibilityValue(matchCase ? "On" : "Off")
        Group {
      Button {
        move(backwards: true)
      } label: {
        Label("Previous match", systemImage: "chevron.up").touchTarget()
      }
            .keyboardShortcut("g", modifiers: [.command, .shift])
      Button {
        move()
      } label: {
        Label("Next match", systemImage: "chevron.down").touchTarget()
      }
            .keyboardShortcut("g")
        }.disabled(count == 0)
    Button {
          close()
          #if os(macOS)
            editor.view.window?.makeFirstResponder(editor.view)
          #else
            editor.view.becomeFirstResponder()
          #endif
    } label: {
      Label("Close find", systemImage: "xmark").touchTarget()
    }
        .keyboardShortcut(.cancelAction)
  }

  #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
  #endif
  var body: some View {
    #if os(iOS)
      let compact = width == .compact
    #else
      let compact = false
    #endif
    let count = matches?.ranges.count ?? 0
    VStack(spacing: 6) {
      HStack {
        Button {
          replacing.toggle()
        } label: {
          Image(systemName: replacing ? "chevron.down" : "chevron.right").touchTarget()
        }.accessibilityLabel("Show replacement field")
        TextField("Find in note", text: $query)
          .focused($focused).onSubmit { move() }
        if !compact { controls(count) }
      }.labelStyle(.iconOnly)
      if compact { HStack(spacing: 4) { controls(count) }.labelStyle(.iconOnly) }
      if replacing {
        HStack {
          TextField("Replace with", text: $replacement)
          Button("Replace") { replace(all: false) }.disabled(count == 0)
          Button("Replace All") { replace(all: true) }.disabled(count == 0)
        }
      }
    }
    .textFieldStyle(.roundedBorder).autocorrectionDisabled()
    #if os(iOS)
      .textInputAutocapitalization(.never)
    #endif
    .buttonStyle(.borderless)
    .padding(10)
    .background(.bar)
    .alert(
      "Replace All would insert more than 16 MiB. Use a shorter replacement.",
      isPresented: $tooLarge
    ) {
      Button("OK") {}
    }
    .onDisappear { scan?.cancel(); editor.showMatch(nil) }
    .onChange(of: request, initial: true) { focused = true }
    .onChange(of: query) { refresh(select: true) }
    .onChange(of: matchCase) { refresh(select: true) }
    .onChange(of: FindSource(text: text)) { _, value in
      if !scannedText.utf8.elementsEqual(value.text.utf8) { refresh(select: false) }
    }
  }
}
