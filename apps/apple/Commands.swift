import SwiftUI

enum NoteCommand: String, CaseIterable {
  case graph = "Open graph"
  case todos = "Open to-dos"
  case collections = "Open Canvas and Bases"
  case layouts = "Bookmarks and workspaces"
  case reader = "Open reading view"
  case outline = "Outline, folding and footnotes"
  case find = "Find and replace"
  case quick = "Quick switcher"
  case today = "Open today’s note"
  case newNote = "New note"
  case properties = "Edit properties"
  case split = "Open reference pane"
  case swap = "Swap panes"
  case close = "Close reference pane"
  case beside = "Split side by side"
  case below = "Split stacked"
  case otherPane = "Focus other pane"
  case movePane = "Move tab to other pane"
  case closePane = "Close this pane"
  case source = "Switch to Source"
  case formatted = "Switch to Formatted"
  case save = "Save note"
  case bold = "Bold selection"
  case italic = "Italicize selection"
  case highlight = "Highlight selection"
  case code = "Inline code"
  case due = "Set due date"
  case indent = "Indent lines"
  case outdent = "Outdent lines"
  case move = "Rename or move note"
  case settings = "Capture and attachments"
  case preferences = "Settings"
  case sync = "Private sync"

  var shortcut: String {
    switch self {
    case .find: "⌘F"
    case .quick: "⌘O"
    case .newNote: "⌘N"
    case .today: "⇧⌘D"
    case .save: "⌘S"
    case .bold: "⌘B"
    case .italic: "⌘I"
    case .properties: "⇧⌘P"
    case .split: "⌘\\"
    case .otherPane: "⌥⌘\\"
    #if os(macOS)
      case .preferences: "⌘,"
    #endif
    default: ""
    }
  }

  /// Icons for the actions the mobile editing toolbar offers.
  var symbol: String {
    switch self {
    case .bold: "bold"
    case .italic: "italic"
    case .highlight: "highlighter"
    case .code: "chevron.left.forwardslash.chevron.right"
    case .indent: "increase.indent"
    case .outdent: "decrease.indent"
    case .find: "magnifyingglass"
    case .outline: "list.bullet.indent"
    case .properties: "list.bullet.rectangle"
    case .due: "calendar"
    case .save: "square.and.arrow.down"
    default: "command"
    }
  }
}

struct CommandPalette: View {
  @AppStorage("cairn.editorKeys") private var keys = EditorKeys.initial()
  let commands: [NoteCommand]
  let choose: (NoteCommand) -> Void
  @State private var query = ""
  @State private var row = 0
  @FocusState private var focused: Bool
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let results = commands.filter { command in
      query.split(whereSeparator: \.isWhitespace).allSatisfy {
        command.rawValue.localizedCaseInsensitiveContains(String($0))
      }
    }
    NavigationStack {
      VStack(spacing: 0) {
        TextField("Find a command", text: $query).textFieldStyle(.plain).padding()
          .focused($focused).autocorrectionDisabled()
          .onSubmit { if results.indices.contains(row) { choose(results[row]) } }
          .onKeyPress(.downArrow) {
            row = min(row + 1, max(0, results.count - 1))
            return .handled
          }
          .onKeyPress(.upArrow) {
            row = max(0, row - 1)
            return .handled
          }
          .onChange(of: query) { _, _ in row = 0 }
        Divider()
        ScrollViewReader { proxy in
          ScrollView {
            VStack(spacing: 2) {
              ForEach(results.indices, id: \.self) { i in
                let command = results[i]
                Button {
                  choose(command)
                } label: {
                  HStack {
                    Text(command.rawValue)
                    Spacer()
                    Text(keys[command].map { "⌃⌘" + $0.uppercased() } ?? command.shortcut)
                      .foregroundStyle(.secondary)
                  }.padding(10).background(
                    row == i ? Color.cairn.opacity(0.16) : .clear,
                    in: RoundedRectangle(cornerRadius: 8)
                  )
                  .contentShape(Rectangle())
                }.buttonStyle(.plain).id(i)
              }
            }.padding(8)
          }.onChange(of: row) { _, i in proxy.scrollTo(i) }
            .overlay { if results.isEmpty { ContentUnavailableView.search(text: query) } }
        }
      }.navigationTitle("Commands")
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }.frame(minWidth: 300, minHeight: 380).onAppear { focused = true }
  }
}

extension EditorSession {
  func wrap(_ delimiter: String) {
    #if os(macOS)
      let range = view.selectedRange()
      let source = view.string as NSString
    #else
      let range = view.selectedRange
      let source = view.text as NSString
    #endif
    guard range.location != NSNotFound, NSMaxRange(range) <= source.length else { return }
    let inner = source.substring(with: range)
    insert(delimiter + inner + delimiter, at: range)
    let selection = NSRange(location: range.location + delimiter.utf16.count, length: range.length)
    #if os(macOS)
      view.setSelectedRange(selection)
    #else
      view.selectedRange = selection
    #endif
  }
}

struct ExploreButtons: View {
  let library: Library
  /// Passed in, because observing the library here would close an open submenu on every refresh.
  let locked: Bool
  /// The note menu lists Reading view on its own, beside the other note views.
  var reading = true
  var body: some View {
    Group {
      if reading, let path = library.selection, !VaultIndex.isInk(path) {
        Button("Reading view…", systemImage: "book") { library.action = .reader }
      }
      Button("To-dos…", systemImage: "checklist") { library.action = .todos }
      Button("Graph…", systemImage: "point.3.connected.trianglepath.dotted") {
        library.action = .graph
      }
      Button("Canvas and Bases…", systemImage: "rectangle.3.group") {
        library.action = .collections
      }
      Button("Bookmarks and workspaces…", systemImage: "bookmark") { library.action = .layouts }
    }.disabled(locked)
  }
}
