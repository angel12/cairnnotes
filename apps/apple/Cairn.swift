import SwiftUI
import UniformTypeIdentifiers

@main struct Cairn: App {
  #if os(iOS)
    @Environment(\.scenePhase) private var appPhase
  #else
    @NSApplicationDelegateAdaptor(CairnAppDelegate.self) private var appDelegate
  #endif
  var body: some Scene {
    WindowGroup { Workspace().tint(.cairn) }
      #if os(iOS)
        .onChange(of: appPhase) { _, phase in
          if phase == .background { BackgroundSync.schedule() }
        }
        .backgroundTask(.appRefresh(BackgroundSync.identifier)) {
          await BackgroundSync.refresh()
        }
      #endif
      #if os(macOS)
        // Reserve Command-P and Shift-Command-P for the focused workspace.
        .commands {
          CommandGroup(replacing: .printItem) {
            Button("Page Setup…") { NSApp.runPageLayout(nil) }
            Button("Print…") {
              NSApp.sendAction(#selector(NSView.printView(_:)), to: nil, from: nil)
            }
          }
        }
      #endif
    #if os(macOS)
      Settings { SettingsWindow().tint(.cairn) }
    #endif
  }
}

#if os(macOS)
  private struct SettingsWindow: View {
    @AppStorage("cairn.theme") private var theme = "System"
    var body: some View {
      AppSettings().frame(width: 480, height: 460).preferredColorScheme(Theme.scheme(theme))
    }
  }
#endif

#if os(macOS)
  /// Quitting (⌘Q, logout, restart) can end the app inside the autosave pause.
  /// Write every window's latest edit, or its draft, before the process exits.
  @MainActor final class CairnAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
      Library.autosaveAllWindows()
      return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
      NoteRecorder.stopForTermination()
      Library.autosaveAllWindows()
    }
  }
#endif

struct NoteView: View {
  let root: URL
  let url: URL
  let path: String
  @ObservedObject var library: Library
  private var disk: VaultDisk { VaultDisk(root: root) }
  private var file: NoteFile { NoteFile(root: root, url: url) }
  let sample: Bool
  @Binding var dirty: Bool
  @EnvironmentObject private var sidebarInset: SidebarInset
  /// False when a reference pane is stacked below, so the status bar is mid-window.
  var atWindowBottom = true
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dynamicTypeSize) private var typeSize
  #if os(macOS)
    @Environment(\.openSettings) private var openSettings
  #endif
  @StateObject private var drafts = DraftPipeline()
  @State private var syncPending = false
  /// Last sample sync failed before staging anything; cleared by a retry or an edit.
  @State private var syncFailed = false
  @State private var wordCount = 0
  @State private var wordGeneration = 0
  @State private var original: Data?
  @State private var bodyText = ""
  @State private var loadRevision = 0
  @State private var liveStatus = ""
  @State private var showingSyncStatus = false
  @State private var pendingIndexRevision: UUID?
  @State private var liveSessionID = UUID()
  @AppStorage("collaborationName") private var collaborationName = ""
  @State private var status = "Opening…"
  private var busy: Bool { library.busy }
  @State private var hasTables = false
  @State private var composition: NoteComposition?
  @State private var confirmTrash = false
  @State private var presentsSheet = false
  @State private var links: [NoteLink] = []
  @State private var previewImage: String?
  @State private var pdf: PDFLocation?
  @State private var pickingAttachment = false
  @State private var showingOutline = false
  @State private var outlineSource = ""
  @State private var footnoteReturn: (source: String, range: NSRange)?
  @State private var findRequest: UUID?
  @State private var showingCommands = false
  @State private var pendingCommand: NoteCommand?
  @State private var properties: Properties?
  @State private var dating: Todo?
  @State private var suggestions: [VaultIndex.QuickResult] = []
  @State private var suggestionRequest: LinkRequest?
  @State private var linkRequest: LinkRequest?
  @State private var pendingLink: (LinkRequest, String)?
  @State private var pendingVisit: Visit?
  @State private var tableSheet: TableSheet?
  @State private var pendingCell: TableEdit?
  @StateObject private var recorder = NoteRecorder()
  @State private var editingAudioLinks: [NoteLink] = []
  private var recordings: [String] {
    let current = links.isEmpty && dirty ? editingAudioLinks : links
    var seen = Set<String>()
    return current.filter(\.embed).compactMap { library.index.target($0, from: path) }
      .filter { VaultIndex.isAudio($0) && seen.insert($0).inserted }
  }
  private var images: [String] {
    var seen = Set<String>()
    return links.filter(\.embed).compactMap { library.index.target($0, from: path) }.filter {
      VaultIndex.isImage($0) && seen.insert($0).inserted
    }
  }
  @AppStorage("cairn.editorKeys") private var keys = EditorKeys.initial()
  #if os(iOS)
    @AppStorage("cairn.mobileTools") private var tools = MobileTools.standard
  #endif
  @StateObject private var editor = EditorSession()
  @AppStorage("editorMode") private var mode = EditorMode.formatted
  private var stateFile: URL {
    url.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Welcome.yrs")
  }

  /// This note's pane receives the window's commands.
  private var focused: Bool { library.selection == path }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let findRequest {
        NoteFindBar(editor: editor, text: bodyText, request: findRequest) {
          self.findRequest = nil
        }.disabled(!available(.find))
      }
      SourceEditor(
        text: Binding(get: { bodyText }, set: update), loadRevision: loadRevision,
        editable: !busy && !syncPending && !library.loading && original != nil,
        session: editor, mode: mode
      )
      if mode == .formatted, findRequest == nil, original != nil {
        BlockTools(
          context: editor.context, editor: editor, source: bodyText, index: library.index,
          disk: disk, path: path, editTable: openTables
        )
        .disabled(
          busy || syncPending || library.loading || library.noteSheetOpen || library.action != nil)
      }
      #if os(iOS)
        if !tools.rawValue.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
              ForEach(tools.actions, id: \.self) { command in
                Button {
                  run(command)
                } label: {
                  Label(command.rawValue, systemImage: command.symbol).labelStyle(.iconOnly)
                    .touchTarget()
                }
                .disabled(!available(command) || library.noteSheetOpen || library.action != nil)
                .accessibilityShowsLargeContentViewer {
                  Label(command.rawValue, systemImage: command.symbol)
                }
              }
            }.padding(.horizontal, 8)
          }.fixedSize(horizontal: false, vertical: true).buttonStyle(.borderless)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
      #endif
      if recorder.active {
        RecordingBar(recorder: recorder, insert: insertRecording)
      }
      if !recordings.isEmpty || (mode == .formatted && !images.isEmpty) { attachments }
      footer
    }
    .onChange(of: findRequest) { _, request in editor.context.findOpen = request != nil }
    .onChange(of: recorder.active) { _, active in library.recording = active }
    .alert(
      "Recording",
      isPresented: Binding(get: { recorder.issue != nil }, set: { if !$0 { recorder.issue = nil } })
    ) {
      Button("OK") {}
    } message: {
      Text(recorder.issue ?? "")
    }
    .toolbar {
      // Two panes share the window's toolbar and shortcuts. They act on the focused one.
      if focused {
        ToolbarItem(placement: .primaryAction) { linksMenu }
        ToolbarItem(placement: .primaryAction) {
          SteadyMenu(state: noteMenuState) { noteMenu }.equatable()
        }
      }
    }
    #if os(iOS)
      // Menu items only register shortcuts while open on iPad; keep ⌘S live.
      .background {
        if focused {
          Button("Save", action: save).keyboardShortcut("s").disabled(
            !dirty || busy || library.noteSheetOpen || library.action != nil
          )
          .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
      }
    #endif
    .background { if focused { shortcuts } }
    .onChange(
      of: showingOutline || showingCommands || properties != nil || tableSheet != nil
        || linkRequest != nil || previewImage != nil || pdf != nil || pickingAttachment
        || composition != nil || confirmTrash || dating != nil
    ) { _, presented in
      presentsSheet = presented
      library.noteSheetOpen = presented
    }
    .sheet(
      isPresented: $showingCommands,
      onDismiss: {
        if let command = pendingCommand {
          pendingCommand = nil
          run(command)
        }
      }
    ) {
      CommandPalette(commands: NoteCommand.allCases.filter(available)) { command in
        pendingCommand = command
        showingCommands = false
      }
    }
    .sheet(item: $composition) { plan in
      CompositionSheet(plan: plan, library: library, root: root)
    }
    .sheet(item: $linkRequest, onDismiss: finishLink) { request in
      LinkBrowser(index: library.index, request: request) { result, fragment in
        if request.inserting {
          guard editor.liveText.utf8.elementsEqual(request.source.utf8),
            let markup = request.replacement(
              result, fragment: fragment, index: library.index, from: path)
          else { return false }
          pendingLink = (request, markup)
        } else {
          pendingVisit = Visit(path: result.path, fragment: fragment)
        }
        return true
      }
    }
    .sheet(item: $properties) { model in
      PropertySheet(properties: model) { updated, length in
        let range = NSRange(location: 0, length: length)
        guard available(.properties), editor.view.isEditable, !editor.liveComposing,
          let current = try? Properties(editor.liveText),
          current.header.utf8.elementsEqual(model.header.utf8)
        else {
          library.error = "The note changed. Reopen Properties to try again."
          return
        }
        if !model.header.utf8.elementsEqual(updated.utf8) {
          editor.insert(updated, at: range)
        }
      }
    }
    .sheet(item: $dating) { todo in
      DuePicker(todo: todo) { due in
        guard available(.due), editor.view.isEditable, !editor.liveComposing,
          editor.liveText.utf8.elementsEqual(todo.source.utf8)
        else {
          library.error = "The note changed. Try setting the due date again."
          return
        }
        do { editor.apply(try todo.dueEdit(due)) } catch {
          library.error = error.localizedDescription
        }
      }
    }
    .sheet(isPresented: $showingOutline) {
      NoteOutline(source: outlineSource, initial: editor.presentation.folds) { folds, jump in
        editor.applyOutline(folds, jump: jump, source: outlineSource)
      }
    }
    .sheet(
      item: $tableSheet,
      onDismiss: {
        guard let edit = pendingCell else { return }
        pendingCell = nil
        guard !busy, !syncPending, !library.loading, original != nil,
          edit.apply(to: editor)
        else {
          library.error =
            "The note changed or is unavailable. Reopen Tables to edit the current version."
          return
        }
      }
    ) { sheet in
      TableViewer(sheet: sheet) { edit in
        guard editor.view.isEditable, !editor.liveComposing,
          edit.source.utf8.elementsEqual(editor.liveText.utf8)
        else { return false }
        pendingCell = edit
        return true
      }
    }
    .task(id: bodyText) { await suggestLinks() }
    .task(id: bodyText) {
      guard bodyText.contains("|") else { hasTables = false; return }
      do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
      let found = await Task.detached(priority: .utility) { [bodyText] in
        let result = markdownTables(source: bodyText)
        return !result.tables.isEmpty || !result.notices.isEmpty
      }.value
      if !Task.isCancelled { hasTables = found }
    }
    .task(id: bodyText) {
      guard dirty else { editingAudioLinks = links.filter(\.embed); return }
      guard bodyText.utf8.count > 32_000 else { return }
      do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
      let updated = await Task.detached(priority: .userInitiated) { [bodyText] in
        VaultIndex.audioLinks(in: bodyText)
      }.value
      if !Task.isCancelled { editingAudioLinks = updated }
    }
    .task(id: liveTaskID) { await collaborate() }
    .onAppear {
      if original == nil { read() }
      recorder.observe(disk, path: path)
      editor.noteURL = url
      library.note(path).composer = editor
      editor.view.pasteImage = paste
      editor.view.activate = activate
      editor.view.onFocus = { library.focusNote(path) }
    }
    .onChange(of: library.syncIndexRevision) { pendingIndexRevision = library.syncIndexRevision }
    .task(id: pendingIndexRevision) {
      guard pendingIndexRevision != nil else { return }
      while editor.liveComposing {
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      }
      guard !Task.isCancelled, library.isOpen(path), !dirty, let text = library.index.text[path],
        let original, original != Data(text.utf8),
        editor.applyLiveText(text)
      else { return }
      self.original = Data(text.utf8)
      library.openNotes[path]?.incoming = nil
      footnoteReturn = nil
      bodyText = text
      links = library.index.links[path] ?? []
      recount()
    }
    .onChange(of: scenePhase) { _, phase in if phase != .active { flushAutosave() } }
    .onDisappear {
      // The other pane may be recording or showing a sheet of its own.
      if recorder.active { library.recording = false }
      recorder.close()
      if presentsSheet { library.noteSheetOpen = false }
      flushAutosave()
      if let note = library.openNotes[path], note.composer === editor { note.composer = nil }
      editor.noteURL = nil
      editor.view.pasteImage = nil
      editor.view.activate = nil
      editor.view.onFocus = nil
    }
    .onChange(of: library.pane(showing: path)?.anchor, initial: true) { _, fragment in
      if let fragment {
        DispatchQueue.main.async {
          guard library.pane(showing: path)?.anchor == fragment else { return }
          editor.reveal(fragment, in: bodyText)
          library.updatePane(showing: path) { $0.anchor = nil }
        }
      }
    }
    .onChange(of: library.pane(showing: path)?.markerJump, initial: true) { _, todo in
      if let todo {
        DispatchQueue.main.async {
          guard library.pane(showing: path)?.markerJump == todo else { return }
          // Offsets only fit the text they were read from.
          if editor.liveText.utf8.elementsEqual(todo.source.utf8),
            let marker = Int(exactly: todo.task.marker)
          {
            editor.reveal(NSRange(location: marker, length: 0))
          }
          library.updatePane(showing: path) { $0.markerJump = nil }
        }
      }
    }
    .confirmationDialog("Move this note to Trash?", isPresented: $confirmTrash) {
      Button("Move to Trash", role: .destructive) {
        let record = library.syncAction(from: path)
        library.perform { [path] disk in
          try disk.trash(path)
          record()
          return nil
        }
      }
    } message: {
      Text("Automatic sync also moves this note to Trash on connected devices.")
    }
    .sheet(item: $pdf) { PDFReader(disk: disk, location: $0) }
    .fileImporter(isPresented: $pickingAttachment, allowedContentTypes: [.data]) { result in
      do { captureFile(try result.get()) } catch {
        if !((error as? CocoaError)?.code == .userCancelled) {
          library.error = error.localizedDescription
        }
      }
    }
    .sheet(isPresented: Binding(get: { previewImage != nil }, set: { _ in previewImage = nil })) {
      if let previewImage {
        NavigationStack {
          LocalImage(disk: disk, path: previewImage).padding().navigationTitle(previewImage)
            .toolbar { Button("Done") { self.previewImage = nil } }
        }.frame(minWidth: 300, minHeight: 320)
      }
    }
  }

  private var liveTaskID: String {
    guard !sample, original != nil, scenePhase == .active, library.action == nil,
      !library.loading, library.error == nil
    else { return "" }
    return library.liveRevision.uuidString + path
  }

  @MainActor private func collaborate() async {
    liveStatus = ""
    editor.showPeers([])
    guard !liveTaskID.isEmpty else { return }
    let revision = library.liveRevision
    func active() -> Bool {
      !Task.isCancelled && library.root == root && library.isOpen(path)
        && library.liveRevision == revision && library.action == nil
        && library.error == nil
    }
    while active() {
      do {
        let generation = SavedPair.generation
        guard
          let entry = try SavedPair.read(root).first(where: {
            $0.live == true && $0.coedit == true
              && ($0.folder.isEmpty || path.hasPrefix($0.folder + "/"))
          })
        else { return }
        try entry.checkFolder(root)
        let report = entry.pair.folderOnly == true ? try await entry.pair.membership() : nil
        let engine = try VaultSync(
          root: root, scope: entry.folder, pair: entry.pair,
          keys: try report.map(entry.pair.keys) ?? [], expectedIdentity: entry.folderIdentity)
        guard
          let (version, file, state) = try await engine.liveBase(
            path: entry.folder.isEmpty ? path : String(path.dropFirst(entry.folder.count + 1)))
        else {
          if active() { liveStatus = "Waiting for sync" }
          try await Task.sleep(for: .seconds(5))
          continue
        }
        let access = await engine.liveAccess
        guard active() else { return }
        if report == nil && access == nil {
          liveStatus = "Coediting paused"
          library.syncNeedsAttention = true
          library.syncMessage = "Update the sync server to coedit this vault."
          return
        }
        let label = collaborationName.trimmingCharacters(in: .whitespacesAndNewlines)
        let roleLabel = (report?.role == "viewer" || access == .viewer) ? "Viewer " : "Editor "
        let name =
          label.isEmpty
          ? (entry.pair.owner == true
            ? "Owner" : roleLabel + (entry.pair.memberID ?? liveSessionID.uuidString).prefix(4)) : label
        let live = try LiveSync(
          pair: entry.pair, report: report, privateAccess: access, version: version,
          file: file, state: state, name: name, sessionID: liveSessionID)
        guard active() else { return }
        library.note(path).liveSession = live
        while active() && SavedPair.generation == generation {
          try await live.pull(ifNeeded: live.streaming)
          guard active(), SavedPair.generation == generation else { break }
          if !library.locked && !library.noteSheetOpen && !editor.liveComposing {
            try entry.checkFolder(root)
            let next: String
            let selection: NSRange
            do {
              (next, selection) = try live.reconcile(bodyText, selection: editor.liveSelection, disk: original)
            } catch NoteError.changed where live.viewer {
              editor.showPeers([])
              liveStatus = "Coediting paused"
              library.syncNeedsAttention = true
              library.syncMessage = "Reconcile this viewer’s local edits in Private sync to resume coediting."
              return
            }
            if !next.utf8.elementsEqual(bodyText.utf8) {
              guard editor.applyLiveText(next, selection: selection) else { throw SyncFault.busy }
              update(next)
            }
            let peers = live.cursors()
            editor.showPeers(peers)
            liveStatus =
              live.viewer ? "Viewing live" : peers.isEmpty ? "Live" : "Live · \(peers.count + 1)"
            do { try await live.publish(caret: editor.liveCaret, length: editor.liveSelection.length) } catch SyncFault.http(412) {
              // Another editor won the append, or membership rotated.
              if let report, try await entry.pair.membership().epoch != report.epoch { break }
              try await live.pull()
              continue
            }
          }
          try await Task.sleep(for: .milliseconds(live.streaming ? 65 : 350))
        }
        if active() {
          liveStatus = ""
          editor.showPeers([])
        }
      } catch SyncFault.busy {
        guard active() else { return }
        editor.showPeers([])
        liveStatus = "Waiting for sync"
        try? await Task.sleep(for: .seconds(1))
      } catch {
        guard active() else { return }
        editor.showPeers([])
        liveStatus = "Coediting paused"
        library.syncNeedsAttention = true
        library.syncMessage = "Coediting · " + error.localizedDescription
        try? await Task.sleep(for: .seconds(4))
      }
    }
  }

  private func available(_ command: NoteCommand) -> Bool {
    guard !busy, !library.loading, !syncPending, original != nil else { return false }
    switch command {
    case .source: return mode != .source
    case .formatted: return mode != .formatted
    case .save: return dirty
    case .split: return !library.isSplit
    case .swap:
      return library.isSplit || (library.reference != nil && library.reference != path)
    case .close: return library.reference != nil
    case .beside, .below:
      return !library.locked && (!library.isSplit || library.stacked != (command == .below))
    case .otherPane: return library.isSplit
    case .movePane: return !library.locked && (library.isSplit || library.tabs.count > 1)
    case .closePane: return library.isSplit && !library.locked
    case .move, .sync: return !library.dirty
    default: return true
    }
  }

  private func run(_ command: NoteCommand) {
    guard available(command) else { return }
    library.focusNote(path)
    if [.bold, .italic, .highlight, .code, .due].contains(command) {
      guard editor.view.isEditable, !editor.liveComposing else { return }
    }
    switch command {
    case .reader: library.action = .reader
    case .graph: library.action = .graph
    case .todos: library.action = .todos
    case .collections: library.action = .collections
    case .layouts: library.action = .layouts
    case .outline:
      guard !editor.liveComposing else { return }
      outlineSource = editor.liveText
      showingOutline = true
    case .find: findRequest = UUID()
    case .quick: library.action = .quick
    case .today: library.openToday()
    case .newNote: library.action = .note
    case .properties:
      do { properties = try Properties(bodyText) } catch {
        library.error = error.localizedDescription
      }
    case .split: library.action = .reference
    case .swap: library.swapPanes()
    case .close: library.reference = nil
    case .beside, .below: library.split(stacked: command == .below)
    case .otherPane: library.focusOtherPane()
    case .movePane: library.moveTab(path, from: library.focusedPane, to: nil)
    case .closePane: library.closePane(library.focusedPane)
    case .source: mode = .source
    case .formatted: mode = .formatted
    case .save: save()
    case .bold: editor.wrap("**")
    case .italic: editor.wrap("*")
    case .highlight: editor.wrap("==")
    case .code: editor.wrap("`")
    case .due:
      guard let todo = editor.todoAtCaret(path: path) else {
        library.error = "Move the cursor to a to-do, such as “- [ ] Pack the tent”, and try again."
        return
      }
      dating = todo
    case .indent, .outdent: editor.indentLines(outdent: command == .outdent)
    case .move: library.action = .move
    case .settings: library.action = .capture
    case .preferences:
      #if os(macOS)
        openSettings()
      #else
        library.action = .settings
      #endif
    case .sync: library.action = .sync
    }
  }

  private var shortcuts: some View {
    HStack {
      Button("Find and replace") { run(.find) }.keyboardShortcut("f")
      Button("Commands") { showingCommands = true }.keyboardShortcut("p")
      Button("Properties") { run(.properties) }.keyboardShortcut(
        "p", modifiers: [.command, .shift])
      Button("Reference pane") { run(.split) }.keyboardShortcut("\\")
      ForEach([NoteCommand.highlight, .code, .outline], id: \.self) { command in
        Button(command.rawValue) { run(command) }.editorShortcut(keys[command])
      }
      Button("Bold") { run(.bold) }.keyboardShortcut("b")
      Button("Italic") { run(.italic) }.keyboardShortcut("i")
    }.disabled(
      busy || library.loading || syncPending || original == nil || library.action != nil
        || library.noteSheetOpen
    )
    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
  }

  private func suggestLinks() async {
    suggestions = []
    suggestionRequest = nil
    guard dirty, !editor.liveComposing, editor.liveSelection.length == 0 else { return }
    let selection = editor.liveSelection
    let request = LinkRequest(source: bodyText, selection: selection)
    guard request.range.length > 0 else { return }
    do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
    let term = String(request.query.prefix { $0 != "#" })
    let matches = await Task.detached(priority: .userInitiated) { [snapshot = library.index] in
      Array(snapshot.quickResults(term).prefix(5))
    }.value
    guard !Task.isCancelled, editor.liveSelection == selection else { return }
    suggestionRequest = request
    suggestions = matches
  }

  @ViewBuilder private var linkSuggestions: some View {
    if let request = suggestionRequest, !suggestions.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack {
          Button("Dismiss", systemImage: "xmark") { suggestions = [] }.labelStyle(.iconOnly)
          ForEach(suggestions, id: \.path) { result in
            Button {
              suggestions = []
              guard editor.liveSelection.length == 0,
                request.range
                  == LinkRequest(source: editor.liveText, selection: editor.liveSelection).range,
                let markup = request.replacement(
                  result, fragment: request.fragment, index: library.index, from: path)
              else { status = "Move the cursor to a Markdown link and try again."; return }
              pendingLink = (request, markup)
              finishLink()
            } label: {
              Text(verbatim: (result.alias.map { $0 + " · " } ?? "") + result.path)
            }
          }
        }.padding(6).buttonStyle(.bordered)
      }
    }
  }

  private func finishLink() {
    defer { pendingLink = nil; pendingVisit = nil }
    if let visit = pendingVisit { library.navigate(visit.path, fragment: visit.fragment, from: path) }
    if let (request, markup) = pendingLink {
      guard available(.properties), editor.view.isEditable, !editor.liveComposing,
        editor.liveText.utf8.elementsEqual(request.source.utf8)
      else {
        library.error = "The note changed. Reopen Insert link."
        return
      }
      editor.expandFolds(at: request.range)
      editor.insert(markup, at: request.range)
    }
  }

  private var linksMenu: some View {
    let incoming = library.index.backlinks(path)
    return Menu {
      Button("Insert link…", systemImage: "link.badge.plus") {
        linkRequest = LinkRequest(source: editor.liveText, selection: editor.liveSelection)
      }.disabled(!available(.properties))
      Button("Preview notes…", systemImage: "eye") {
        linkRequest = LinkRequest(source: "", selection: NSRange(), target: "")
      }
      Button("Unlinked mentions…", systemImage: "text.magnifyingglass") {
        library.action = .mentions
      }
      Button("Browse tags…", systemImage: "tag") { library.action = .tags }
      Section("Links in this note") {
        if links.isEmpty { Text("None") }
        ForEach(links, id: \.start) { link in
          Button(link.target, systemImage: link.embed ? "photo" : "arrow.up.right") {
            follow(link)
          }
        }
      }
      Section("Backlinks") {
        if incoming.isEmpty { Text("None") }
        ForEach(incoming, id: \.self) { name in
          Button(name, systemImage: "arrow.uturn.backward") { library.navigate(name, from: path) }
            .disabled(library.locked)
        }
      }
    } label: {
      Label("Links (\(links.count + incoming.count))", systemImage: "link")
    }
    .help("Links and backlinks")
  }

  /// Everything the note menu displays. Actions read live state when chosen, so
  /// anything that adds, removes, checks or disables an item belongs here.
  private struct NoteMenuState: Equatable {
    let path: String
    let revision: UUID?
    let split: Bool
    let stacked: Bool
    let movable: Bool
    let unsaved: Bool
    let mode: EditorMode
    let dirty: Bool
    let busy: Bool
    let loading: Bool
    let locked: Bool
    let syncPending: Bool
    let unavailable: Bool
    let recording: Bool
    let composing: Bool
    let returnRange: NSRange?
    let tables: Bool
    let templates: [String]
  }

  private var noteMenuState: NoteMenuState {
    NoteMenuState(
      path: path, revision: library.pane(showing: path)?.editorRevision,
      split: library.isSplit, stacked: library.stacked, movable: library.tabs.count > 1,
      unsaved: library.dirty,
      mode: mode, dirty: dirty, busy: busy, loading: library.loading, locked: library.locked,
      syncPending: syncPending, unavailable: original == nil, recording: recorder.active,
      composing: editor.liveComposing,
      returnRange: footnoteReturn?.source.utf8.elementsEqual(bodyText.utf8) == true
        ? footnoteReturn?.range : nil,
      tables: hasTables, templates: library.templates)
  }

  private func openTables() {
    guard !busy, !syncPending, !library.loading, original != nil,
      !editor.liveComposing, editor.view.isEditable
    else { return }
    let source = editor.liveText
    let result = markdownTables(source: source)
    if result.tables.isEmpty {
      status = result.notices.first ?? "No Markdown tables found."
    } else {
      tableSheet = TableSheet(source: source, result: result)
    }
  }

  private var noteMenu: some View {
    Menu {
      Picker("Editor mode", selection: $mode) {
        Label("Formatted", systemImage: "text.alignleft").tag(EditorMode.formatted)
        Label("Source", systemImage: "chevron.left.forwardslash.chevron.right")
          .tag(EditorMode.source)
      }
      .pickerStyle(.inline)
      Divider()
      Button("Save", systemImage: "square.and.arrow.down") { save() }
        #if os(macOS)
          .keyboardShortcut("s")
        #endif
        .disabled(!dirty || busy)
      Button("Find and replace", systemImage: "magnifyingglass") { run(.find) }
        .disabled(!available(.find))
      Button("Outline and footnotes", systemImage: "list.bullet.indent") { run(.outline) }
        .disabled(!available(.outline))
      if noteMenuState.returnRange != nil {
        Button("Return to reference", systemImage: "arrow.uturn.backward") {
          guard let back = footnoteReturn, !editor.liveComposing,
            back.source.utf8.elementsEqual(editor.liveText.utf8)
          else {
            return
          }
          editor.reveal(back.range)
          footnoteReturn = nil
        }
      }
      Button("Reading view…", systemImage: "book") { library.action = .reader }
        .disabled(library.locked)
      Button("Properties…", systemImage: "list.bullet.rectangle") { run(.properties) }.disabled(
        !available(.properties))
      if hasTables {
        Button("Tables", systemImage: "tablecells", action: openTables).disabled(
          busy || syncPending || original == nil || editor.liveComposing)
      }
      Divider()
      insertMenu
      Menu("Go to", systemImage: "arrow.forward.circle") {
        Button("Quick switcher…", systemImage: "magnifyingglass") { library.action = .quick }
          .disabled(library.locked)
        Button("Open today’s note", systemImage: "calendar") { library.openToday() }
          .disabled(library.locked)
        Button("New note", systemImage: "square.and.pencil") { library.action = .note }
          .disabled(library.locked)
        Button("Open reference pane…", systemImage: "rectangle.split.2x1") { run(.split) }
          .disabled(!available(.split))
        Divider()
        ForEach([NoteCommand.beside, .below, .movePane, .otherPane, .closePane], id: \.self) {
          command in
          Button(command.rawValue) { run(command) }.disabled(!available(command))
        }
        Divider()
        ExploreButtons(library: library, locked: library.locked, reading: false)
      }
      Menu("Manage note", systemImage: "folder") {
        Button("Rename or move…", systemImage: "folder") { library.action = .move }
          .disabled(dirty || library.locked)
        Button("Extract or merge a copy…", systemImage: "doc.on.doc") {
          guard !editor.liveComposing, !dirty, editor.liveText.utf8.elementsEqual(bodyText.utf8)
          else { return }
          composition = NoteComposition(
            path: path, source: bodyText, selection: editor.liveSelection, index: library.index)
        }.disabled(!available(.move) || library.locked)
        Button("Local versions…", systemImage: "clock.arrow.circlepath") {
          library.action = .versions
        }.disabled(dirty || library.locked || syncPending || original == nil)
      }
      Button("Commands…", systemImage: "command") { showingCommands = true }.disabled(
        !available(.properties))
      Button("Private sync…", systemImage: "lock.icloud") { library.action = .sync }
        .disabled(library.dirty || library.locked)
      #if DEBUG
        if sample {
          Button("Sync sample", systemImage: "arrow.triangle.2.circlepath") {
            Task { await sync() }
          }
          .disabled(original == nil || busy || dirty)
        }
      #endif
      Divider()
      if dirty {
        Button("Discard changes", systemImage: "arrow.uturn.backward", role: .destructive) {
          read(discard: true)
        }
        .disabled(busy)
      }
      Button("Move to Trash", systemImage: "trash", role: .destructive) { confirmTrash = true }
        .disabled(dirty || library.locked)
    } label: {
      Label("Note options", systemImage: "line.3.horizontal")
    }
    .menuIndicator(.hidden)
    .help("Note options")
  }

  private var insertMenu: some View {
    Menu("Insert", systemImage: "plus") {
      Button("Due date…", systemImage: "calendar") { run(.due) }.disabled(!available(.due))
      Button("Attach file…", systemImage: "paperclip") { pickingAttachment = true }
        .disabled(!available(.properties))
      Button("Paste image", systemImage: "photo") {
        if let bytes = CairnTextView.clipboardImage() {
          paste(bytes)
        } else {
          status = "Copy an image first."
        }
      }.disabled(busy || syncPending || original == nil)
      Button("Record audio", systemImage: "mic") { recorder.start(disk, path: path) }
        .disabled(recorder.active || busy || syncPending || library.loading || original == nil)
      Menu("Insert template", systemImage: "doc.on.doc") {
        ForEach(library.templates, id: \.self) { name in
          Button(name) {
            guard let source = library.index.text[name] else {
              status = "Template unavailable · " + name
              return
            }
            guard available(.properties), editor.view.isEditable, !editor.liveComposing else { return }
            do {
              let (text, range) = try Properties.insertion(
                template: NoteStamp().render(source, for: path), source: editor.liveText,
                selection: editor.liveSelection)
              editor.expandFolds(at: range)
              editor.insert(text, at: range)
            } catch { library.error = error.localizedDescription }
          }
        }
        Divider()
        Button("Capture and attachments…") { library.action = .capture }
          .disabled(library.locked)
      }.disabled(busy || syncPending || original == nil)
    }
  }

  private var attachments: some View {
    VStack(alignment: .leading, spacing: 0) {
      Divider()
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 10) {
          ForEach(recordings, id: \.self) { name in
            RecordingPlayer(disk: disk, path: name)
          }
          ForEach(mode == .formatted ? images : [], id: \.self) { name in
            Button {
              previewImage = name
            } label: {
              VStack(spacing: 4) {
                LocalImage(disk: disk, path: name)
                  .frame(width: 72, height: 56)
                  .background(Color.secondary.opacity(0.08))
                  .clipShape(RoundedRectangle(cornerRadius: 6))
                  .overlay(
                    RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.25)))
                Text((name as NSString).lastPathComponent)
                  .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                  .frame(width: 72)
              }
            }
            .buttonStyle(.plain)
            .help("Preview " + name)
          }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
      }
    }
  }

  private var statusIcon: (String, Color) {
    if busy || library.loading { return ("arrow.triangle.2.circlepath", .secondary) }
    if dirty { return ("circle.fill", .orange) }
    if syncPending || syncFailed || original == nil {
      return ("exclamationmark.triangle.fill", .yellow)
    }
    return ("checkmark.circle.fill", .green)
  }

  /// Counts on a background task after a typing pause. A newer request
  /// supersedes older ones, so stale counts are dropped.
  func recount(after delay: Duration = .zero) {
    wordGeneration += 1
    let generation = wordGeneration
    let text = bodyText
    Task {
      if delay > .zero { try? await Task.sleep(for: delay) }
      guard generation == wordGeneration else { return }
      let count = await Task.detached(priority: .utility) { Self.countWords(text) }.value
      guard generation == wordGeneration else { return }
      wordCount = count
    }
  }

  nonisolated static func countWords(_ text: String) -> Int {
    var count = 0
    var inWord = false
    for scalar in text.unicodeScalars {
      let space = scalar.properties.isWhitespace
      if !space && !inWord { count += 1 }
      inWord = !space
    }
    return count
  }

  private var footerStatus: String {
    if library.syncProgress != nil { return library.syncMessage ?? status }
    switch status {
    case "Saved locally", "Local only", "Sample · saved locally":
      if let folder = library.automaticSyncFolder(for: path),
        let result = library.automaticSyncResults[folder] { return result }
      return library.syncNeedsAttention ? library.syncMessage ?? status : status
    default:
      return status
    }
  }

  private var footer: some View {
    VStack(spacing: 0) {
      linkSuggestions
      Divider()
      HStack(spacing: 6) {
        Image(systemName: statusIcon.0).foregroundStyle(statusIcon.1)
          .imageScale(.small)
        if let progress = library.syncProgress {
          ProgressView(value: progress).frame(width: 40).accessibilityLabel("Sync progress")
        } else if let message = library.syncMessage {
          Button {
            showingSyncStatus = true
          } label: {
            Image(
              systemName: library.syncNeedsAttention
                ? "icloud.slash" : "arrow.triangle.2.circlepath"
            )
            .foregroundStyle(library.syncNeedsAttention ? Color.orange : Color.cairn)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Sync status. " + message)
          .popover(isPresented: $showingSyncStatus) {
            VStack(alignment: .leading, spacing: 10) {
              Text("Sync status").font(.headline)
              Text(message).fixedSize(horizontal: false, vertical: true)
              Button("Private sync…") {
                showingSyncStatus = false
                library.action = .sync
              }.disabled(library.dirty || library.locked)
            }.padding().frame(idealWidth: 280).presentationCompactAdaptation(.popover)
          }
        }
        if !liveStatus.isEmpty {
          Text(liveStatus).foregroundStyle(Color.cairn).lineLimit(1)
        }
        Text(footerStatus).lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 12)
        if let count = editor.selectionCount {
          let words = count.words == 1 ? "1 word" : "\(count.words) words"
          let chars = count.characters == 1 ? "1 character" : "\(count.characters) characters"
          Text("Selected · \(words) · \(chars)")
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            .accessibilityLabel("Selection, \(words), \(chars)")
        } else {
          Text("\(wordCount) words").monospacedDigit().lineLimit(1).fixedSize()
          // At the largest text sizes the save state needs this space more.
          if !typeSize.isAccessibilitySize {
            Text("·")
            Text(mode == .formatted ? "Formatted" : "Source").lineLimit(1).fixedSize()
          }
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      .padding(.horizontal, 16)
      #if os(macOS)
        .frame(minHeight: BottomBar.height)
        .padding(.bottom, atWindowBottom ? sidebarInset.bottom : 0)
      #else
        .padding(.vertical, 6)
      #endif
    }
    .background(.bar)
    .accessibilityElement(children: .contain)
  }

  func activate(_ offset: Int) -> Bool {
    guard mode == .formatted, !busy, !library.loading else { return false }
    if let range = editor.followFootnote(at: offset) {
      footnoteReturn = (editor.liveText, range)
      return true
    }
    if let link = links.first(where: { offset >= $0.start && offset < $0.start + $0.length }) {
      follow(link)
      return true
    }
    let source = bodyText as NSString
    if source.length >= 3, offset >= 0, offset < source.length {
      let near = source.substring(
        with: NSRange(
          location: max(0, offset - 2), length: min(5, source.length - max(0, offset - 2))))
      if near.contains("["), near.contains("]") {
        for span in markdownSpans(source: bodyText)
        where offset >= span.start && offset < span.start + span.length {
          if case .task(let checked) = span.style {
            editor.insert(
              checked ? " " : "x", at: NSRange(location: Int(span.start) + 1, length: 1))
            return true
          }
        }
      }
    }
    return false
  }

  func follow(_ link: NoteLink) {
    guard let target = library.index.target(link, from: path) else {
      status = "Missing or ambiguous · " + link.target
      if link.wiki {
        linkRequest = LinkRequest(source: "", selection: NSRange(), target: link.target)
      }
      return
    }
    if target.lowercased().hasSuffix(".pdf") {
      do { pdf = try PDFLocation(path: target, fragment: link.fragment) } catch {
        library.error = error.localizedDescription
      }
      return
    }
    if VaultIndex.isImage(target) {
      previewImage = target
      return
    }
    guard library.index.documents.contains(target) else {
      status = "Attachment · " + target
      return
    }
    library.navigate(target, fragment: link.fragment, from: path)
  }

  private func insertRecording(_ clip: NoteAttachment) throws {
    guard library.root == root, library.isOpen(path), !busy, !syncPending, original != nil
    else { throw VaultIssue("Wait for the note to finish loading, then retry.") }
    editor.commitComposition()
    let selection = editor.liveSelection
    let previous = bodyText as NSString
    var added: String?
    do {
      let settings = try library.attachmentSettings(for: path)
      let destination = try settings.attachmentPath(clip.name, beside: path)
      let target = settings.attachment == "./" ? clip.name : "/" + destination
      let asset = try clip.install(in: disk, beside: path, settings: settings) { embed in
        if !VaultIndex.audioLinks(in: bodyText).contains(where: { $0.target == target }) {
          guard selection.location != NSNotFound, NSMaxRange(selection) <= previous.length else {
            throw VaultIssue("Select an insertion point and retry.")
          }
          let proposed = previous.replacingCharacters(in: selection, with: embed)
          guard VaultIndex.audioLinks(in: proposed).contains(where: {
              $0.target == target && $0.start == selection.location
          }) else {
            throw VaultIssue("Move the cursor to regular Markdown text and retry the recording.")
          }
          editor.insert(embed)
          added = embed
        }
        guard VaultIndex.audioLinks(in: bodyText).contains(where: { $0.target == target }),
          saveOpenNote()
        else {
          throw VaultIssue("Couldn’t save the recording link. Retry insertion or keep it for later.")
        }
      }
      library.index.addAsset(asset)
    } catch {
      // Undo only this insertion, preserving a selection it replaced and any merged edits.
      if let added, selection.location != NSNotFound, NSMaxRange(selection) <= previous.length {
        let range = NSRange(location: selection.location, length: added.utf16.count)
        if NSMaxRange(range) <= bodyText.utf16.count, (bodyText as NSString).substring(with: range) == added {
          editor.insert(previous.substring(with: selection), at: range)
          editor.liveSelection = selection
          flushAutosave()
        }
      }
      throw error
    }
  }

  func paste(_ bytes: Data) {
    captureFile(nil, image: bytes)
  }

  private func captureFile(_ url: URL?, image: Data? = nil) {
    guard !busy, !syncPending, original != nil else { return }
    let revision = library.pane(showing: path)?.editorRevision
    let snapshot = editor.liveText
    let selection = editor.liveSelection
    status = "Adding attachment…"
    Task { [disk, path, root] in
      do {
        let file = try await Task.detached(priority: .userInitiated) {
          if let url { return try CapturedFile.read(url) }
          guard let image, let png = CairnTextView.pngData(image) else {
            throw VaultIssue("This image format cannot be pasted.")
          }
          return CapturedFile(name: "Image-" + UUID().uuidString + ".png", bytes: png)
        }.value
        guard library.root == root, library.isOpen(path),
          revision == library.pane(showing: path)?.editorRevision,
          !library.locked, !syncPending
        else { throw NoteError.changed }
        let account = try SyncIdentity.account(root)
        let reservation = VaultReservation(account)
        await reservation.acquire()
        defer { reservation.release() }
        guard library.root == root, library.isOpen(path),
          revision == library.pane(showing: path)?.editorRevision,
          !library.needsSyncReload(account), !library.locked, !syncPending
        else { throw NoteError.changed }
        let settings = try library.attachmentSettings(for: path)
        let (asset, embed) = try await Task.detached {
          try file.install(disk, note: path, settings: settings)
        }.value
        guard library.root == root else { return }
        library.index.addAsset(asset)
        library.syncGeneration = UUID()
        guard
          library.insertPastedImage(
            embed, at: path, revision: revision, snapshot: snapshot, selection: selection)
        else { status = "Attachment saved as " + asset; return }
      } catch { status = error.localizedDescription }
    }
  }

  func update(_ value: String) {
    guard let original else { return }
    footnoteReturn = nil
    bodyText = value
    syncFailed = false
    recount(after: .milliseconds(400))
    status = "Saving…"
    // Stale offsets must never activate a link while typing.
    links = []
    if value.utf8.count <= 32_000 { editingAudioLinks = VaultIndex.audioLinks(in: value) }
    library.stageDraft(
      drafts, disk: disk, path: path, original: original, text: value,
      canRebase: { !editor.liveComposing }
    ) {
      [base = $original, parsed = $links, message = $status] saved, links, status in
      if let saved {
        if !saved.elementsEqual(value.utf8), let merged = String(data: saved, encoding: .utf8) {
          guard editor.applyLiveText(merged) else {
            library.note(path).incoming = (path, original, saved)
            pendingIndexRevision = UUID()
            return
          }
          footnoteReturn = nil
          bodyText = merged
          recount()
        }
        base.wrappedValue = saved
      }
      parsed.wrappedValue = links
      message.wrappedValue = status
    }
  }

  func flushAutosave() {
    guard library.root == root, library.isOpen(path) else { return }
    saveOpenNote()
  }

  @discardableResult private func saveOpenNote() -> Bool {
    library.openNotes[path].map { library.autosave($0) } ?? true
  }

  enum Loaded: Equatable {
    /// Editable: `body` is the note's text, or a draft reopened over `original`.
    case note(original: Data, body: String, draft: Draft?)
    /// The draft conflicted with the note and was recovered into a separate copy.
    case recovered(String)
  }

  /// Load the note, reopening `draft` over it when it still applies. Throws on any failure,
  /// so the caller enables editing only once the text has actually been loaded.
  static func load(_ file: NoteFile, disk: VaultDisk, draft: Draft?) throws -> Loaded {
    let data = try file.read()
    guard let text = String(data: data, encoding: .utf8) else { throw NoteError.invalidText }
    guard let draft else { return .note(original: data, body: text, draft: nil) }
    let recovered = try disk.recover(draft)
    guard recovered == draft.path else { return .recovered(recovered) }
    return .note(original: data, body: draft.body, draft: draft)
  }

  func read(discard: Bool = false, afterRecovery: Bool = false) {
    // Read-only until the text is loaded: a keystroke into an empty or stale
    // buffer would otherwise be saved over the note.
    original = nil
    do {
      if sample { syncPending = SampleStore(file: file, state: stateFile).pending }
      let listed = try library.index.drafts.first(where: { $0.path == path }).flatMap {
        try disk.currentDraft($0)
      }
      let loaded = try Self.load(file, disk: disk, draft: discard || afterRecovery ? nil : listed)
      guard case .note(let data, let body, let draft) = loaded else {
        if case .recovered(let copy) = loaded {
          status = "Your edits are in " + copy
          library.focusNote(path)
          library.open(root, select: copy)
          library.error = "Another editor changed the original. Your edits are in " + copy
        }
        return
      }
      let text = String(decoding: data, as: UTF8.self)
      if discard {
        try drafts.clear(disk: disk, path: path)
        if let listed { try disk.clear(path, session: listed.session) }
      }
      if discard || afterRecovery { library.saved(path: path, body: text) }
      if let draft, !body.utf8.elementsEqual(data) {
        // This editor now owns the draft; its save or discard removes it.
        try drafts.adopt(draft, disk: disk)
      }
      original = data
      footnoteReturn = nil
      bodyText = body
      if draft != nil, body.utf8.elementsEqual(data) { library.saved(path: path, body: text) }
      loadRevision += 1
      dirty = Data(bodyText.utf8) != data
      if dirty && !syncPending {
        update(bodyText)
        return
      }
      links = noteLinks(source: bodyText)
      status = sample ? "Sample · saved locally" : "Local only"
      if syncPending { status = "Interrupted sync · retry Sync sample to finish" }
      if discard { syncFailed = false }
      recount()
    } catch { status = error.localizedDescription }
  }

  func save() {
    guard dirty, library.root == root, library.isOpen(path), !busy, !library.loading else { return }
    if library.openNotes[path]?.installing == true {
      saveOpenNote()
      return
    }
    if library.openNotes[path]?.renamedTo != nil {
      guard saveOpenNote(), dirty else { return }
    }
    do {
      status = try replace(Data(bodyText.utf8)) ? "Saved locally" : "Saved · local history unavailable"
    } catch NoteError.changed {
      do {
        let copy =
          (path as NSString).deletingPathExtension + " recovered "
          + String(UUID().uuidString.prefix(8)) + ".md"
        try disk.create(copy, data: Data(bodyText.utf8))
        try drafts.clear(disk: disk, path: path)
        dirty = false
        if recorder.active || library.recording {
          // Keep the recorder bound to the original, with a fresh base for its embed.
          library.addRecoveredNote(copy, body: bodyText)
          read(afterRecovery: true)
        } else {
          library.focusNote(path)
          library.open(root, select: copy)
        }
        library.error =
          "Another editor changed the original. Your edits were saved separately in " + copy
      } catch { status = error.localizedDescription }
    } catch { status = error.localizedDescription }
  }

  func replace(_ data: Data) throws -> Bool {
    guard let original else { throw NoteError.unavailable }
    let destination = library.openNotes[path]?.renamedTo ?? path
    let retained = try disk.saveNote(destination, data: data, expecting: original)
    self.original = data
    dirty = false
    let saved = String(decoding: data, as: UTF8.self)
    library.saved(path: destination, body: saved)
    links = library.index.links[destination] ?? []
    try drafts.clear(disk: disk, path: path)
    return retained
  }

  #if DEBUG
  /// Development-only: exchanges the sample note with the loopback fixture relay.
  func sync() async {
    guard let original, !dirty, !library.locked else { return }
    library.busy = true
    defer { library.busy = false }
    let store = SampleStore(file: file, state: stateFile)
    do {
      let data = try await Task.detached(priority: .userInitiated) {
        if let recovered = try store.resume() { return recovered }
        guard let seed = Bundle.main.url(forResource: "Welcome", withExtension: "yrs") else {
          throw NoteError.unavailable
        }
        let local = try store.prepare(original: original, seed: seed)
        guard let relay = URL(string: "http://127.0.0.1:47391") else {
          throw URLError(.badURL)
        }
        let result = try await SampleSync.exchange(local, server: relay)
        try store.stage(result, expecting: original)
        guard let merged = try store.resume() else { throw NoteError.changed }
        return merged
      }.value
      syncPending = false
      syncFailed = false
      self.original = data
      footnoteReturn = nil
      bodyText = String(decoding: data, as: UTF8.self)
      loadRevision += 1
      library.saved(path: path, body: bodyText)
      links = library.index.links[path] ?? []
      try drafts.clear(disk: disk, path: path)
      recount()
      status = "Sample synced"
    } catch {
      syncPending = store.pending
      syncFailed = !syncPending
      status =
        (syncPending ? "Sync pending · retry before editing · " : "Sync failed · ")
        + error.localizedDescription
    }
  }
  #endif

}

/// Rebuilding a menu closes its open submenu, and the library publishes on every
/// sync poll and vault refresh. Rebuild only when the displayed state changes.
struct SteadyMenu<State: Equatable, Content: View>: View, Equatable {
  let state: State
  @ViewBuilder let content: () -> Content
  static func == (lhs: Self, rhs: Self) -> Bool { lhs.state == rhs.state }
  var body: some View { content() }
}

extension View {
  @ViewBuilder func navigationSubtitleOnMac(_ subtitle: String) -> some View {
    #if os(macOS)
      navigationSubtitle(subtitle)
    #else
      self
    #endif
  }

  @ViewBuilder func navigationBarBackButtonHiddenOnMobile(_ hidden: Bool) -> some View {
    #if os(iOS)
      navigationBarBackButtonHidden(hidden)
    #else
      self
    #endif
  }
}

extension Library {
  // An image can finish writing after a tab round trip. The original editor
  // may be detached, or selection may have changed ahead of SwiftUI's views.
  func insertPastedImage(
    _ embed: String, at path: String, revision: UUID?, snapshot: String, selection range: NSRange
  ) -> Bool {
    guard let root, pane(showing: path)?.editorRevision == revision, !locked,
      let composer = openNotes[path]?.composer, composer.noteURL == root.appending(path: path),
      composer.view.isEditable, !composer.liveComposing,
      composer.liveText.utf8.elementsEqual(snapshot.utf8),
      Range(range, in: snapshot) != nil
    else { return false }
    composer.insert(embed, at: range)
    return true
  }
}
