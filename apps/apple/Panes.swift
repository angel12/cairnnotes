import SwiftUI
import UniformTypeIdentifiers

extension Library {
  nonisolated static let tabLimit = 8

  // Pins belong to the vault and lead every pane. Ordinary tabs belong to their pane.
  // `paths` and `selected` describe the focused pane.
  func restoreTabs(_ paths: [String], root: URL, documents: Set<String>, selected: String?) {
    let data = UserDefaults.standard.data(forKey: WorkspaceSettings.key(root)) ?? Data()
    var seen = Set<String>()
    func available(_ path: String) -> String? {
      guard let i = documents.firstIndex(of: path), seen.insert(path).inserted else { return nil }
      return documents[i]
    }
    savedPinOrder = WorkspaceSettings.decode(data).pinnedTabs ?? []
    var pins: [String] = []
    for path in savedPinOrder {
      if let visible = available(path) { pins.append(visible) }
      if pins.count == Self.tabLimit - 1 { break }
    }
    pinnedTabs = pins
    for i in panes.indices {
      let focused = panes[i].id == focusedPane
      var others = Set(pins)
      let ordinary = (focused ? paths : panes[i].tabs).compactMap { path -> String? in
        guard let n = documents.firstIndex(of: path), others.insert(path).inserted else { return nil }
        return documents[n]
      }
      panes[i].tabs = Array((pins + ordinary).prefix(Self.tabLimit))
      if let shown = focused ? selected : panes[i].selection,
        let n = documents.firstIndex(of: shown)
      {
        panes[i].track(documents[n], pins: pins.count)
      }
    }
  }

  func togglePin(_ path: String) {
    guard !locked, let owner = pane(holding: path) else { return }
    var pins = pinnedTabs
    if let i = pins.firstIndex(of: path) {
      pins.remove(at: i)
    } else {
      guard pins.count < Self.tabLimit - 1 else { return }
      pins.append(path)
    }
    savePins(pins)
    guard !pins.contains(path), !pinnedTabs.contains(path) else { return }
    // An unpinned tab stays in one pane, unless the other is showing it.
    for i in panes.indices where panes[i].id != owner.id && panes[i].selection != path {
      panes[i].tabs.removeAll { $0 == path }
    }
  }

  /// The pane a tab belongs to. Every pane lists the pins, so prefer where the note is shown.
  private func pane(holding path: String) -> NotePane? {
    pane(showing: path) ?? (tabs.contains(path) ? focused : panes.first { $0.tabs.contains(path) })
  }

  private func savePins(_ pins: [String]) {
    guard let root else { return }
    if let account = try? SyncIdentity.account(root),
      needsSyncReload(account) || VaultReservation.isHeld(account)
    {
      error = "Refresh the vault before changing pinned tabs."
      return
    }
    let key = WorkspaceSettings.key(root)
    let defaults = UserDefaults.standard
    do {
      var settings = WorkspaceSettings()
      if let data = defaults.data(forKey: key) {
        settings = try JSONDecoder().decode(WorkspaceSettings.self, from: data)
      }
      let documents = Set(index.documents)
      guard (settings.pinnedTabs ?? []) == savedPinOrder else {
        restoreTabs(tabs, root: root, documents: documents, selected: selection)
        error = "Pinned tabs changed in another window. Review them and try again."
        return
      }
      // A provider may have made another pinned note temporarily unavailable.
      let retained = savedPinOrder.filter { !pinnedTabs.contains($0) && !pins.contains($0) }
      settings.pinnedTabs = pins + retained
      defaults.set(try JSONEncoder().encode(settings), forKey: key)
      restoreTabs(tabs, root: root, documents: documents, selected: selection)
    } catch {
      self.error = "Could not save pinned tabs. " + error.localizedDescription
    }
  }

  func canMoveTab(_ path: String, by delta: Int, in id: NotePane.ID? = nil) -> Bool {
    guard !locked, let tabs = panes.first(where: { $0.id == id ?? focusedPane })?.tabs,
      let i = tabs.firstIndex(of: path), tabs.indices.contains(i + delta)
    else { return false }
    return pinnedTabs.contains(path) == pinnedTabs.contains(tabs[i + delta])
  }

  func moveTab(_ path: String, by delta: Int, in id: NotePane.ID? = nil) {
    guard canMoveTab(path, by: delta, in: id),
      let pane = panes.firstIndex(where: { $0.id == id ?? focusedPane }),
      let i = panes[pane].tabs.firstIndex(of: path)
    else { return }
    var ordered = panes[pane].tabs
    ordered.insert(ordered.remove(at: i), at: i + delta)
    if pinnedTabs.contains(path) {
      savePins(Array(ordered.prefix(pinnedTabs.count)))
    } else {
      panes[pane].tabs = ordered
    }
  }

  /// Move a tab within its pane, to the other pane, or into a new split. `next` is the
  /// tab it should precede. A move that cannot save both notes first changes nothing.
  @discardableResult
  func moveTab(
    _ path: String, from source: NotePane.ID, to target: NotePane.ID?, before next: String? = nil
  ) -> Bool {
    guard !locked, let from = panes.first(where: { $0.id == source }), from.tabs.contains(path)
    else { return false }
    let pinned = pinnedTabs.contains(path)
    if target == source {
      guard next != path, let i = panes.firstIndex(where: { $0.id == source }) else { return false }
      guard pinned else {
        panes[i].place(path, before: next, pins: pinnedTabs.count)
        return true
      }
      var pins = pinnedTabs.filter { $0 != path }
      pins.insert(path, at: next.flatMap { pins.firstIndex(of: $0) } ?? pins.count)
      if pins != pinnedTabs { savePins(pins) }
      return true
    }
    let other = panes.first { $0.id != source }
    guard target == nil || target == other?.id else { return false }
    // The target stops showing its current note, so the source may show that one next.
    let replacement =
      from.selection == path ? from.neighbor(of: path) { $0 != path } : from.selection
    if other == nil, replacement == nil {
      error = "Open another note before splitting the window."
      return false
    }
    guard settle([from.selection == path ? path : nil, other.flatMap { $0.selection }]) else {
      return false
    }
    var left = from
    if !pinned { left.tabs.removeAll { $0 == path } }
    if left.selection != replacement { left.open(replacement, pins: pinnedTabs.count) }
    var right = other ?? NotePane(tabs: pinnedTabs)
    if right.selection != path {
      right.open(path, pins: pinnedTabs.count)
      search = ""
    }
    right.place(path, before: next, pins: pinnedTabs.count)
    var arranged = panes.compactMap { pane -> NotePane? in
      if pane.id == left.id { return replacement == nil ? nil : left }
      return pane.id == right.id ? right : pane
    }
    if other == nil { arranged.append(right) }
    commit(arranged, focus: right.id)
    return true
  }

  /// Open a note in the other pane, splitting the window if it has only one.
  @discardableResult
  func openBeside(_ path: String) -> Bool {
    guard !locked else { return false }
    if selection == path { return moveTab(path, from: focusedPane, to: nil) }
    guard selection != nil else { return select(path) }
    let other = panes.first { $0.id != focusedPane }
    if other?.selection != path { guard settle([other?.selection]) else { return false } }
    var right = other ?? NotePane(tabs: pinnedTabs)
    right.open(path, pins: pinnedTabs.count)
    search = ""
    commit(
      other == nil ? panes + [right] : panes.map { $0.id == right.id ? right : $0 },
      focus: right.id)
    return true
  }

  /// Split the window, or turn an existing split. The reference note, if any, becomes editable.
  func split(stacked: Bool) {
    guard !locked else { return }
    self.stacked = stacked
    guard !isSplit else { return }
    if let reference, reference != selection, index.documents.contains(reference) {
      openBeside(reference)
    } else {
      action = .split
    }
  }

  @discardableResult
  func closePane(_ id: NotePane.ID) -> Bool {
    guard !locked, let closing = panes.first(where: { $0.id == id }),
      let other = panes.first(where: { $0.id != id })
    else { return false }
    if let path = closing.selection, let note = openNotes[path] {
      guard autosave(note) else { return false }
    }
    commit([other], focus: other.id)
    return true
  }

  // MARK: Focus

  /// Commands, the sidebar and sheets follow the focused pane. The keyboard moves with it,
  /// so typing never goes to a note other than the one that looks active.
  func focusPane(_ id: NotePane.ID) {
    guard id != focusedPane, panes.contains(where: { $0.id == id }) else { return }
    let previous = composer
    focusedPane = id
    transferKeyboard(from: previous, to: id)
  }

  func transferKeyboard(from previous: EditorSession?, to id: NotePane.ID) {
    // Invalidate any responder callback queued before this navigation.
    previous?.view.focusRevision &+= 1
    guard let previous, previous.view.hasKeyboard else { return }
    DispatchQueue.main.async { [weak self, weak previous] in
      guard let self, focusedPane == id, let previous, previous.view.hasKeyboard else { return }
      if let composer, composer !== previous {
        composer.view.takeKeyboard()
      } else {
        previous.view.releaseKeyboard()
      }
    }
  }

  func focusNote(_ path: String) {
    if let pane = pane(showing: path) { focusPane(pane.id) }
  }

  func focusOtherPane() {
    guard let other = panes.first(where: { $0.id != focusedPane }) else { return }
    focusPane(other.id)
    DispatchQueue.main.async { [weak self] in
      guard let self, focusedPane == other.id else { return }
      composer?.view.takeKeyboard()
    }
  }

  /// Follow a link from the pane that shows `source`, whichever pane has the focus.
  func navigate(_ path: String, fragment: String? = nil, from source: String) {
    guard !locked else { return }
    focusNote(source)
    navigate(path, fragment: fragment)
  }

  func closeTab(_ path: String) {
    guard !locked, !pinnedTabs.contains(path), tabs.contains(path) else { return }
    if selection == path {
      let next = focused.neighbor(of: path) { !isShownElsewhere($0) }
      if next == nil, isSplit {
        closePane(focusedPane)
        return
      }
      guard select(next) else { return }
      search = ""
      anchor = nil
    }
    tabs.removeAll { $0 == path }
  }

  func cycleTab(_ delta: Int) {
    guard !locked, let selection, let i = tabs.firstIndex(of: selection) else { return }
    let count = tabs.count
    for step in 1...count {
      let next = tabs[((i + delta * step) % count + count) % count]
      if !isShownElsewhere(next) { return navigate(next) }
    }
  }

  func swapPanes() {
    guard !locked else { return }
    if isSplit {
      panes.swapAt(0, 1)
      return
    }
    guard let path = reference, let selection else { return }
    navigate(path)
    if self.selection == path { reference = selection }
  }
}

struct PinTabButton: View {
  @ObservedObject var library: Library
  let path: String
  var body: some View {
    let pinned = library.pinnedTabs.contains(path)
    Button(pinned ? "Unpin tab" : "Pin tab", systemImage: pinned ? "pin.slash" : "pin") {
      library.togglePin(path)
    }
    .disabled(library.locked || (!pinned && library.pinnedTabs.count >= Library.tabLimit - 1))
  }
}

/// A tab being dragged. Only the window it came from accepts it.
struct TabDrag: Codable, Transferable {
  let window: UUID
  let pane: UUID
  let path: String
  // Not a text type, so dropping a tab on an editor cannot insert it into the note.
  static var transferRepresentation: some TransferRepresentation {
    CodableRepresentation(
      contentType: .propertyList, encoder: PropertyListEncoder(), decoder: PropertyListDecoder())
  }
}

extension Library {
  @discardableResult
  func drop(_ tab: TabDrag?, in pane: NotePane.ID, before next: String? = nil) -> Bool {
    guard let tab, tab.window == windowID else { return false }
    var next = next
    // Dragging to the right takes the place of the tab it lands on.
    if tab.pane == pane, let target = next,
      let tabs = panes.first(where: { $0.id == pane })?.tabs,
      let from = tabs.firstIndex(of: tab.path), let to = tabs.firstIndex(of: target), from < to
    {
      next = tabs.indices.contains(to + 1) ? tabs[to + 1] : nil
    }
    return moveTab(tab.path, from: tab.pane, to: pane, before: next)
  }
}

struct NoteTabs: View {
  @ObservedObject var library: Library
  let pane: NotePane
  #if os(macOS)
    private static let spacing: CGFloat = 6
  #else
    // Adjacent touch targets must not overlap, and their frames already add space.
    private static let spacing: CGFloat = 4
  #endif
  private var active: Bool { pane.id == library.focusedPane }

  var body: some View {
    HStack(spacing: 0) {
      ScrollViewReader { proxy in
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: Self.spacing) {
            travelButton("Back", systemImage: "chevron.backward", forward: false)
            travelButton("Forward", systemImage: "chevron.forward", forward: true)
            ForEach(pane.tabs, id: \.self) { path in tab(path).id(path) }
          }
          #if os(macOS)
            .padding(8)
          #else
            .padding(.horizontal, 8).padding(.vertical, 4)
          #endif
        }
        .contentShape(Rectangle())
        .dropDestination(for: TabDrag.self) { tabs, _ in library.drop(tabs.first, in: pane.id) }
        .onChange(of: pane.tabs) { _, _ in
          if let selected = pane.selection { proxy.scrollTo(selected) }
        }
        .onChange(of: pane.selection, initial: true) { _, value in
          if let value { proxy.scrollTo(value) }
        }
      }
      if library.isSplit { paneMenu }
    }
    .background(library.isSplit && active ? Color.cairn.opacity(0.08) : .clear)
    .disabled(library.locked)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(
      library.isSplit ? (active ? "Tabs in the focused pane" : "Tabs in the other pane") : "Tabs")
  }

  private func travelButton(_ title: String, systemImage: String, forward: Bool) -> some View {
    Button {
      library.focusPane(pane.id)
      library.travel(forward: forward)
    } label: {
      Label(title, systemImage: systemImage).touchTarget()
    }
    .labelStyle(.iconOnly).disabled(!library.canTravel(forward: forward, in: pane))
  }

  private func choose(_ path: String) {
    library.focusPane(pane.id)
    library.navigate(path)
  }

  private func close(_ path: String) {
    library.focusPane(pane.id)
    library.closeTab(path)
  }

  private func tab(_ path: String) -> some View {
    let selected = path == pane.selection
    let title = (path as NSString).deletingPathExtension
    return HStack(spacing: 6) {
      tabTitle(path, title: title)
        .help(path)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityActions { tabActions(path) }
      if library.pinnedTabs.contains(path) {
        Image(systemName: "pin.fill").imageScale(.small).padding(4).touchTarget()
          .accessibilityLabel("Pinned")
      } else {
        Button {
          close(path)
        } label: {
          Image(systemName: "xmark").imageScale(.small).padding(4).touchTarget()
        }.accessibilityLabel("Close " + title)
      }
    }
    .buttonStyle(.plain).font(.callout).padding(.leading, 10)
    #if os(macOS)
      .padding(.trailing, 4).padding(.vertical, 4)
    #endif
    .background(
      selected ? Color.cairn.opacity(0.16) : Color.secondary.opacity(0.07),
      in: RoundedRectangle(cornerRadius: 9)
    )
    .contextMenu { tabActions(path) }
    .draggable(TabDrag(window: library.windowID, pane: pane.id, path: path))
    .dropDestination(for: TabDrag.self) { tabs, _ in
      library.drop(tabs.first, in: pane.id, before: path)
    }
  }

  @ViewBuilder private func tabTitle(_ path: String, title: String) -> some View {
    let label = HStack(spacing: 6) {
      if VaultIndex.isInk(path) { Image(systemName: VaultIndex.icon(path)) }
      Text(title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 210).touchTarget()
    }
    #if os(macOS)
      // A button claims the mouse on macOS, and the tab could not be dragged by its title.
      label.contentShape(Rectangle()).onTapGesture { choose(path) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { choose(path) }
    #else
      Button {
        choose(path)
      } label: {
        label
      }
    #endif
  }

  @ViewBuilder private func tabActions(_ path: String) -> some View {
    PinTabButton(library: library, path: path)
    Button("Move tab left", systemImage: "arrow.left") {
      library.moveTab(path, by: -1, in: pane.id)
    }
    .disabled(!library.canMoveTab(path, by: -1, in: pane.id))
    Button("Move tab right", systemImage: "arrow.right") {
      library.moveTab(path, by: 1, in: pane.id)
    }
    .disabled(!library.canMoveTab(path, by: 1, in: pane.id))
    Button(
      library.isSplit ? "Move tab to other pane" : "Move tab to a split",
      systemImage: "rectangle.split.2x1"
    ) {
      library.moveTab(path, from: pane.id, to: nil)
    }
    .disabled(library.locked || (!library.isSplit && pane.tabs.count < 2))
  }

  private var paneMenu: some View {
    Menu {
      Button("Side by side", systemImage: "rectangle.split.2x1") { library.split(stacked: false) }
        .disabled(!library.stacked)
      Button("Stacked", systemImage: "rectangle.split.1x2") { library.split(stacked: true) }
        .disabled(library.stacked)
      Button("Swap panes", systemImage: "arrow.left.arrow.right") { library.swapPanes() }
      Divider()
      Button("Close this pane", systemImage: "xmark") { library.closePane(pane.id) }
    } label: {
      Label("Pane options", systemImage: "ellipsis.circle").touchTarget()
    }
    .labelStyle(.iconOnly).menuIndicator(.hidden).buttonStyle(.borderless).fixedSize()
    .padding(.trailing, 8)
  }
}

// Sidebar and tab updates must not invalidate the read-only editor.
private struct ReferenceText: View, Equatable {
  let text: String
  @StateObject private var editor = EditorSession()
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.text.utf8.elementsEqual(rhs.text.utf8)
  }
  var body: some View {
    SourceEditor(
      text: .constant(text), loadRevision: nil, editable: false, session: editor, mode: .formatted)
  }
}

struct ReferencePane: View {
  @ObservedObject var library: Library
  let path: String
  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Image(systemName: "book")
        Text(path).lineLimit(1).truncationMode(.middle)
        Spacer()
        Button {
          library.action = .reference
        } label: {
          Label("Choose reference", systemImage: "magnifyingglass").touchTarget()
        }
        Button {
          library.swapPanes()
        } label: {
          Label("Swap panes", systemImage: "arrow.left.arrow.right").touchTarget()
        }
        .disabled(library.locked || path == library.selection)
        Button {
          library.reference = nil
        } label: {
          Label("Close reference", systemImage: "xmark").touchTarget()
        }
      }.labelStyle(.iconOnly).font(.callout).buttonStyle(.borderless).padding(12)
      Divider()
      if VaultIndex.isInk(path), let root = library.root {
        InkReader(library: library, root: root, path: path, reference: true)
          .id(library.revision.uuidString + path)
      } else if let text = library.index.text[path] {
        ReferenceText(text: text).equatable()
      } else {
        ContentUnavailableView("Note unavailable", systemImage: "doc.badge.ellipsis")
      }
    }
  }
}

struct NotePanes: View {
  @ObservedObject var library: Library
  let root: URL
  /// The focused note, which names the window.
  let path: String
  #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontal
    @Environment(\.verticalSizeClass) private var vertical
  #endif

  private func choose(_ width: CGFloat) -> PaneArrangement {
    #if os(iOS)
      let compact = horizontal == .compact
      let short = vertical == .compact
    #else
      let compact = false
      let short = false
    #endif
    // The reference pane is only ever beside or below the editor.
    guard library.isSplit else { return width >= 700 ? .columns : .rows }
    return .choose(width: width, compact: compact, short: short, stacked: library.stacked)
  }

  private var title: String {
    ((path as NSString).lastPathComponent as NSString).deletingPathExtension
  }
  private var folder: String { (path as NSString).deletingLastPathComponent }

  var body: some View {
    GeometryReader { geo in
      let arrangement = choose(geo.size.width)
      let panes = container(arrangement)
      VStack(spacing: 0) {
        if library.isSplit, arrangement == .single { panePicker }
        panes {
          ForEach(library.panes) { pane in
            let first = pane.id == library.panes.first?.id
            let last = pane.id == library.panes.last?.id
            let hidden = arrangement == .single && pane.id != library.focusedPane
            if !first, arrangement != .single { Divider() }
            // Hidden panes stay in place to keep their undo history and scroll position.
            PaneView(
              library: library, root: root, pane: pane,
              atWindowBottom: arrangement != .rows
                || (last && (library.isSplit || library.reference == nil))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(hidden ? 0 : 1).allowsHitTesting(!hidden).accessibilityHidden(hidden)
          }
          if let reference = library.reference, !library.isSplit {
            Divider()
            // A Unicode-only rename can change the file URL while String equality stays true.
            ReferencePane(library: library, path: reference).id(Data(reference.utf8))
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
      }
    }
    .navigationTitle(title)
    .navigationSubtitleOnMac(folder.isEmpty ? (library.root?.lastPathComponent ?? "") : folder)
    .navigationBarBackButtonHiddenOnMobile(library.locked)
  }

  private func container(_ arrangement: PaneArrangement) -> AnyLayout {
    switch arrangement {
    case .single: AnyLayout(ZStackLayout())
    case .columns: AnyLayout(HStackLayout(spacing: 0))
    case .rows: AnyLayout(VStackLayout(spacing: 0))
    }
  }

  private var panePicker: some View {
    Picker(
      "Pane",
      selection: Binding(get: { library.focusedPane }, set: { library.focusPane($0) })
    ) {
      ForEach(library.panes) { pane in
        Text(
          pane.selection.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
            ?? "Empty pane"
        ).tag(pane.id)
      }
    }
    .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12).padding(.vertical, 6)
    .disabled(library.locked)
  }
}

private struct PaneView: View {
  @ObservedObject var library: Library
  let root: URL
  let pane: NotePane
  let atWindowBottom: Bool

  private var showsTabs: Bool {
    library.isSplit || !library.pinnedTabs.isEmpty || pane.tabs.count > 1
      || !pane.trail.back.isEmpty || !pane.trail.forward.isEmpty
  }

  var body: some View {
    VStack(spacing: 0) {
      if showsTabs {
        NoteTabs(library: library, pane: pane)
        Divider()
      }
      Group {
        if let path = pane.selection, !library.isSplit || library.index.documents.contains(path) {
          Group {
            if VaultIndex.isInk(path) {
              InkReader(library: library, root: root, path: path, reference: false)
            } else {
              NoteView(
                root: root, url: root.appending(path: path), path: path, library: library,
                sample: root == library.demo && path == "Welcome.md",
                dirty: Binding(
                  get: { library.openNotes[path]?.dirty ?? false },
                  set: { library.setDirty($0, for: path) }),
                atWindowBottom: atWindowBottom)
            }
          }
          .id(pane.editorRevision.uuidString + path)
        } else {
          ContentUnavailableView(
            "No note selected", systemImage: "doc.text",
            description: Text("Pick a note from the sidebar to open it in this pane."))
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      // Markdown handles focus before following links. A second tap handler would undo it.
      .simultaneousGesture(
        TapGesture().onEnded { library.focusPane(pane.id) },
        including: library.isSplit && pane.selection.map(VaultIndex.isInk) == true ? .all : .subviews)
    }
  }
}
