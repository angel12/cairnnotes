import SwiftUI
import os

func collectionError(_ error: Error) -> String {
  if case Failure.Invalid(let reason) = error { return reason }
  return error.localizedDescription
}

struct CanvasBuffer {
  let file: NoteFile
  private(set) var original: Data
  private(set) var source: String
  private(set) var scene: CanvasScene
  private var base: String
  private(set) var checkpoint: Draft?
  private var conflicted = false
  var dirty: Bool { conflicted || !source.utf8.elementsEqual(original) }

  init(disk: VaultDisk, path: String) throws {
    guard let draft = try disk.pendingDraft(path) else {
      try self.init(file: disk.file(path))
      return
    }
    let file = try disk.file(path)
    let bytes = try? file.read()
    try self.init(file: file, data: Data(draft.body.utf8))
    original = bytes ?? Data()
    base = draft.base
    checkpoint = draft
    conflicted = bytes.map { VaultDisk.digest($0) != base } ?? true
  }

  mutating func protect(_ disk: VaultDisk, path: String) throws -> Draft? {
    if dirty {
      let draft = Draft(path: path, base: base, body: source)
      try disk.replaceCanvasDraft(path, expecting: checkpoint, with: draft)
      checkpoint = draft
    } else {
      try discard(disk, path: path)
    }
    return checkpoint
  }

  mutating func discard(_ disk: VaultDisk, path: String) throws {
    try disk.replaceCanvasDraft(path, expecting: checkpoint, with: nil)
    checkpoint = nil
  }

  init(file: NoteFile) throws {
    try self.init(file: file, data: file.read())
  }

  private init(file: NoteFile, data: Data) throws {
    self.file = file
    original = data
    base = VaultDisk.digest(data)
    guard let text = String(data: original, encoding: .utf8) else {
      throw VaultIssue("Expected UTF-8 JSON Canvas.")
    }
    source = text
    scene = try inspectCanvas(source: text)
  }
  mutating func apply(_ change: CanvasChange) throws {
    let updated = try editCanvas(source: source, change: change)
    scene = try inspectCanvas(source: updated)
    source = updated
  }
  /// Moves a card by a step, as keyboard and accessibility actions do. The
  /// change goes through `editCanvas`, which keeps unknown fields.
  mutating func move(_ id: String, by dx: Int32, _ dy: Int32) throws {
    guard let card = scene.cards.first(where: { $0.id == id }) else { return }
    try apply(
      .move(
        id: id, x: CanvasCard.coordinate(CGFloat(card.x) + CGFloat(dx)),
        y: CanvasCard.coordinate(CGFloat(card.y) + CGFloat(dy))))
  }
  mutating func save() throws {
    guard dirty else { return }
    guard !conflicted, FileManager.default.fileExists(atPath: file.url.path) else {
      throw NoteError.changed
    }
    let bytes = Data(source.utf8)
    try file.replace(bytes, expecting: original)
    original = bytes
    base = VaultDisk.digest(bytes)
  }
}

extension CanvasCard {
  static func coordinate(_ n: CGFloat) -> Int32 {
    Int32(max(-10_000_000, min(10_000_000, n.rounded())))
  }
  /// Cards that can appear in `viewport` (canvas coordinates), in scene order
  /// so groups stay behind their contents. Off-screen cards are not built (#129).
  static func visible(_ cards: [CanvasCard], in viewport: CGRect) -> [CanvasCard] {
    cards.filter { $0.frame.intersects(viewport) }
  }
  fileprivate var frame: CGRect {
    CGRect(x: Int(x), y: Int(y), width: Int(width), height: Int(height))
  }
  fileprivate var shade: Color { Self.palette(color) }
  fileprivate static func palette(_ color: String) -> Color {
    switch color {
    case "1": return .red
    case "2": return .orange
    case "3": return .yellow
    case "4": return .green
    case "5": return .cyan
    case "6": return .purple
    default:
      if color.count == 7, color.first == "#", let rgb = UInt32(color.dropFirst(), radix: 16) {
        return Color(
          red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
          blue: Double(rgb & 255) / 255)
      }
      return .teal
    }
  }
  fileprivate func port(_ side: String, defaultRight: Bool) -> CGPoint {
    switch side {
    case "top": return CGPoint(x: frame.midX, y: frame.minY)
    case "bottom": return CGPoint(x: frame.midX, y: frame.maxY)
    case "left": return CGPoint(x: frame.minX, y: frame.midY)
    case "right": return CGPoint(x: frame.maxX, y: frame.midY)
    default: return CGPoint(x: defaultRight ? frame.maxX : frame.minX, y: frame.midY)
    }
  }
}

private struct CardForm: Identifiable {
  let id: String
  let existing: Bool
  var kind: String
  var value: String
  var width: Int32
  var height: Int32
  var x: Int32
  var y: Int32
  var target = ""
  var label = ""
  var edges = [String: CanvasChange]()
  init(_ card: CanvasCard?, at origin: (x: Int32, y: Int32) = (0, 0)) {
    existing = card != nil
    x = card?.x ?? origin.x
    y = card?.y ?? origin.y
    id =
      card?.id
      ?? String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
    kind = card?.kind ?? "text"
    value = card?.caption ?? ""
    width = card?.width ?? 250
    height = card?.height ?? 160
  }
}

// Keep a single writer per board, including while its card sheet is open.
// A dismissed window releases its lease without removing the saved checkpoint.
final class BoardLease {
  private static let owners = OSAllocatedUnfairLock(initialState: Set<String>())
  private var key: String?

  @MainActor func claim(_ disk: VaultDisk, path: String) throws {
    let requested = disk.recovery.appending(path: linkKey(path: path)).path
    if key == requested { return }
    guard key == nil, Self.owners.withLock({ $0.insert(requested).inserted }) else {
      throw VaultIssue("This board is open in another window. Close it there and reopen it here.")
    }
    key = requested
  }

  deinit {
    if let key { _ = Self.owners.withLock { $0.remove(key) } }
  }
}

struct BoardView: View {
  @ObservedObject var library: Library
  let root: URL
  let path: String
  @Environment(\.dismiss) var dismiss
  @State private var lease = BoardLease()
  @State private var buffer: CanvasBuffer?
  @State private var failure: String?
  @State private var edit: CardForm?
  @State private var offset = CGSize.zero
  @GestureState private var pan = CGSize.zero
  @State private var zoom: CGFloat = 1.0
  @State private var conflict = false
  @State private var discard = false
  @State private var status = ""
  private var dirty: Bool { buffer?.dirty == true }

  var body: some View {
    VStack(spacing: 0) {
      if let scene = buffer?.scene {
        GeometryReader { geo in
          ZStack {
            Rectangle().fill(.secondary.opacity(0.04)).contentShape(Rectangle())
              .gesture(
                DragGesture().updating($pan) { value, state, _ in state = value.translation }
                  .onEnded { value in
                    offset.width += value.translation.width
                    offset.height += value.translation.height
                  })
            Canvas { context, _ in
              context.translateBy(
                x: geo.size.width / 2 + offset.width + pan.width,
                y: geo.size.height / 2 + offset.height + pan.height)
              context.scaleBy(x: zoom, y: zoom)
              draw(scene, in: &context)
            }.allowsHitTesting(false)
            let origin = CGPoint(
              x: geo.size.width / 2 + offset.width + pan.width,
              y: geo.size.height / 2 + offset.height + pan.height)
            let viewport = CGRect(
              x: -origin.x / zoom, y: -origin.y / zoom, width: geo.size.width / zoom,
              height: geo.size.height / zoom)
            ForEach(CanvasCard.visible(scene.cards, in: viewport), id: \.id) { card in
              CardTile(
                card: card,
                preview: card.kind == "file"
                  ? library.index.text[card.caption].map { String($0.prefix(320)) } : nil,
                origin: origin, zoom: zoom, edit: { edit = CardForm(card) },
                move: { x, y in apply(.move(id: card.id, x: x, y: y)) },
                nudge: { dx, dy in nudge(card.id, dx, dy) })
            }
            if scene.cards.isEmpty {
              ContentUnavailableView(
                "Empty canvas", systemImage: "rectangle.3.group",
                description: Text("Add a card to get started.")
              ).allowsHitTesting(false)
            }
          }.clipped()
            .onAppear { fit(scene, in: geo.size) }
            .overlay(alignment: .bottomTrailing) {
              HStack {
                Button("Zoom out", systemImage: "minus") { zoom = max(0.01, zoom / 1.3) }
                Button("Fit", systemImage: "arrow.up.left.and.down.right.magnifyingglass") {
                  fit(scene, in: geo.size)
                }
                Button("Zoom in", systemImage: "plus") { zoom = min(3, zoom * 1.3) }
              }.labelStyle(.iconOnly).padding(10).background(.regularMaterial, in: Capsule())
                .padding()
            }
        }
        Divider()
        HStack {
          Button("Card", systemImage: "plus.rectangle") {
            edit = CardForm(
              nil,
              at: (
                CanvasCard.coordinate(-offset.width / zoom - 125),
                CanvasCard.coordinate(-offset.height / zoom - 80)
              ))
          }
          Menu("Cards", systemImage: "list.bullet") {
            ForEach(scene.cards, id: \.id) { card in
              Button(String(card.caption.prefix(32)) + " · " + String(card.id.prefix(6))) {
                edit = CardForm(card)
              }
            }
          }.disabled(scene.cards.isEmpty)
          Spacer()
          Text(status).font(.caption).lineLimit(2)
        }.padding(10)
      } else {
        ContentUnavailableView(
          "Canvas unavailable", systemImage: "rectangle.3.group",
          description: Text(failure ?? "Check the file and reopen this canvas."))
      }
    }.navigationTitle((path as NSString).lastPathComponent)
      .navigationBarBackButtonHiddenOnMobile(dirty)
      .interactiveDismissDisabled(dirty)
      .toolbar {
        if !dirty { Button("Done") { dismiss() } }
        if dirty {
          Button("Discard", role: .destructive) { discard = true }
          Button("Save") { save() }.keyboardShortcut("s")
        }
      }
      .task { if buffer == nil { load() } }
      .sheet(item: $edit) { form in
        CardEditor(form: form, scene: buffer?.scene) { changes in
          try editBoard { next in
            for change in changes { try next.apply(change) }
          }
        }
      }
      .confirmationDialog(
        "Discard canvas changes?", isPresented: $discard, titleVisibility: .visible
      ) {
        Button("Discard", role: .destructive) {
          do {
            try clearDraft()
            dismiss()
          } catch { failure = collectionError(error) }
        }
      }
      .alert("Canvas changed on disk", isPresented: $conflict) {
        Button("Save as copy") { copy() }
        Button("Keep editing", role: .cancel) {}
      } message: {
        Text("Your edits are still here. The newer file will stay untouched.")
      }
      .alert(
        "Canvas",
        isPresented: Binding(
          get: { failure != nil && edit == nil }, set: { if !$0 { failure = nil } })
      ) {
        Button("OK") {}
      } message: {
        Text(failure ?? "")
      }
  }
  private func fit(_ scene: CanvasScene, in size: CGSize) {
    let rect = scene.cards.reduce(CGRect.null) { $0.union($1.frame) }
    guard !rect.isNull else {
      zoom = 1
      offset = .zero
      return
    }
    zoom = max(0.01, min(1, (size.width - 40) / rect.width, (size.height - 70) / rect.height))
    offset = CGSize(width: -rect.midX * zoom, height: -rect.midY * zoom)
  }
  private func draw(_ scene: CanvasScene, in context: inout GraphicsContext) {
    var nodes = [String: CanvasCard]()
    for card in scene.cards { nodes[card.id] = card }
    for wire in scene.wires {
      guard let a = nodes[wire.source], let b = nodes[wire.target] else { continue }
      let right = a.frame.midX < b.frame.midX
      let start = a.port(wire.startSide, defaultRight: right)
      let end = b.port(wire.endSide, defaultRight: !right)
      var line = Path()
      line.move(to: start)
      line.addLine(to: end)
      if wire.arrow {
        let angle = atan2(end.y - start.y, end.x - start.x)
        for delta in [CGFloat(-0.45), CGFloat(0.45)] {
          line.move(to: end)
          line.addLine(
            to: CGPoint(x: end.x - 14 * cos(angle + delta), y: end.y - 14 * sin(angle + delta)))
        }
      }
      context.stroke(
        line, with: .color(wire.color.isEmpty ? .secondary : CanvasCard.palette(wire.color)),
        lineWidth: max(2, 1 / zoom))
      context.draw(
        Text(wire.label).font(.caption),
        at: CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2 - 10))
    }
  }
  private func load() {
    do {
      let loaded = try CanvasBuffer(disk: disk, path: path)
      try lease.claim(disk, path: path)
      buffer = loaded
      status = dirty ? "Recovered draft · Review before saving" : "Drag to move · Tap to edit · Arrow keys or actions move a card"
    } catch { failure = collectionError(error) }
  }
  private var disk: VaultDisk { VaultDisk(root: root) }

  private func clearDraft() throws {
    // Another window may own a newer draft. Closing this one must leave it intact.
    let current = try disk.pendingDraft(path)
    let owned = current == buffer?.checkpoint
    if owned || current == nil { try buffer?.discard(disk, path: path) }
    library.index.drafts.removeAll { $0.path == path }
    if !owned, let current { library.index.drafts.append(current) }
  }

  private func editBoard(_ change: (inout CanvasBuffer) throws -> Void) throws {
    guard var next = buffer else { throw NoteError.unavailable }
    try SavedPair.requireInkAccess(root, path: path)
    try change(&next)
    let draft = try next.protect(disk, path: path)
    buffer = next
    library.index.drafts.removeAll { $0.path == path }
    if let draft { library.index.drafts.append(draft) }
    status = dirty ? "Draft protected" : "Saved"
  }
  private func apply(_ change: CanvasChange) {
    do { try editBoard { try $0.apply(change) } } catch { failure = collectionError(error) }
  }
  private func nudge(_ id: String, _ dx: Int32, _ dy: Int32) {
    do { try editBoard { try $0.move(id, by: dx, dy) } } catch { failure = collectionError(error) }
  }
  private func save() {
    do {
      try SavedPair.requireInkAccess(root, path: path)
      guard try disk.pendingDraft(path) == buffer?.checkpoint
      else { throw NoteError.changed }
      try buffer?.save()
      try clearDraft()
      library.syncGeneration = UUID()
      status = "Saved"
    } catch NoteError.changed { conflict = true } catch { failure = collectionError(error) }
  }
  private func copy() {
    guard let buffer else { return }
    do {
      let name =
        (path as NSString).deletingPathExtension + " recovered " + UUID().uuidString + ".canvas"
      try SavedPair.requireInkAccess(root, path: name)
      try disk.installNew(name, data: Data(buffer.source.utf8))
      try clearDraft()
      library.index.addAsset(name)
      library.syncGeneration = UUID()
      dismiss()
    } catch { failure = collectionError(error) }
  }
}

private struct CardEditor: View {
  @State var form: CardForm
  let scene: CanvasScene?
  let commit: ([CanvasChange]) throws -> Void
  @State private var failure: String?

  private func submit(_ changes: [CanvasChange]) {
    do {
      try commit(changes)
      dismiss()
    } catch { failure = collectionError(error) }
  }
  @Environment(\.dismiss) var dismiss
  var body: some View {
    NavigationStack {
      Form {
        Section("Card") {
          if !form.existing {
            Picker("Type", selection: $form.kind) {
              ForEach(["text", "group", "file", "link"], id: \.self) { Text($0.capitalized) }
            }
          }
          TextField(
            form.kind == "file" ? "Vault file path" : form.kind == "link" ? "URL" : "Text",
            text: $form.value, axis: .vertical
          ).lineLimit(3...12)
          if form.existing {
            TextField("Width", value: $form.width, format: .number)
            TextField("Height", value: $form.height, format: .number)
          }
          // Position lets keyboard and VoiceOver users arrange cards without dragging.
          TextField("X", value: $form.x, format: .number)
          TextField("Y", value: $form.y, format: .number)
        }
        if form.existing, let scene {
          Section("Outgoing connections") {
            ForEach(scene.wires.filter { $0.source == form.id }, id: \.id) { wire in
              if let change = form.edges[wire.id] {
                switch change {
                case .remove: Text("Connection will be removed")
                case .styleEdge(_, let color, let arrow):
                  Label(arrow ? "Arrow" : "Line", systemImage: "circle.fill")
                    .foregroundStyle(CanvasCard.palette(color))
                default: EmptyView()
                }
                Button("Reset connection") { form.edges[wire.id] = nil }
              }
              Menu(
                "Style → " + (scene.cards.first { $0.id == wire.target }?.caption ?? wire.target)
              ) {
                let colors = ["Red", "Orange", "Yellow", "Green", "Cyan", "Purple"]
                ForEach(colors.indices, id: \.self) { i in
                  Menu(colors[i]) {
                    Button("Arrow") {
                      form.edges[wire.id] = .styleEdge(
                        id: wire.id, color: String(i + 1), arrow: true)
                    }
                    Button("Line") {
                      form.edges[wire.id] = .styleEdge(
                        id: wire.id, color: String(i + 1), arrow: false)
                    }
                  }
                }
              }
              Button(
                "Remove → " + (scene.cards.first { $0.id == wire.target }?.caption ?? wire.target),
                role: .destructive
              ) {
                form.edges[wire.id] = .remove(id: wire.id)
              }
            }
            Picker("Connect to", selection: $form.target) {
              Text("None").tag("")
              ForEach(scene.cards.filter { $0.id != form.id }, id: \.id) {
                Text(String($0.caption.prefix(32)) + " · " + String($0.id.prefix(6))).tag($0.id)
              }
            }
            if !form.target.isEmpty { TextField("Connection label", text: $form.label) }
          }
          Button("Delete card and connections", role: .destructive) {
            submit([.remove(id: form.id)])
          }
        }
      }.formStyle(.grouped).navigationTitle("Canvas card")
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
          ToolbarItem(placement: .confirmationAction) {
            Button("Apply") {
              var changes = Array(form.edges.values)
              if form.existing {
                changes.append(
                  .update(id: form.id, content: form.value, width: form.width, height: form.height))
                if let card = scene?.cards.first(where: { $0.id == form.id }),
                  card.x != form.x || card.y != form.y
                {
                  changes.append(.move(id: form.id, x: form.x, y: form.y))
                }
                if !form.target.isEmpty {
                  changes.append(
                    .connect(
                      id: String(UUID().uuidString.prefix(18)).replacingOccurrences(
                        of: "-", with: ""
                      ).lowercased(), source: form.id, target: form.target, label: form.label))
                }
              } else {
                changes.append(.insert(id: form.id, kind: form.kind, content: form.value, x: form.x, y: form.y))
              }
              submit(changes)
            }.disabled(
              !(1...50000).contains(form.width) || !(1...50000).contains(form.height)
                || !(-10_000_000...10_000_000).contains(form.x)
                || !(-10_000_000...10_000_000).contains(form.y)
                || (["link", "file"].contains(form.kind)
                  && form.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            )
          }
        }
    }.frame(minWidth: 300, idealWidth: 480, minHeight: 350)
      .alert("Could not save card", isPresented: Binding(
        get: { failure != nil }, set: { if !$0 { failure = nil } })
      ) { Button("OK") {} } message: { Text(failure ?? "") }
  }
}

/// One card. Its drag offset is local state, so a drag frame re-renders only
/// this card instead of every card on the canvas (#129).
private struct CardTile: View {
  let card: CanvasCard
  let preview: String?
  let origin: CGPoint
  let zoom: CGFloat
  let edit: () -> Void
  let move: (Int32, Int32) -> Void
  let nudge: (Int32, Int32) -> Void
  @GestureState private var drag = CGSize.zero
  private static let step: Int32 = 20

  var body: some View {
    let center = CGPoint(
      x: origin.x + drag.width + card.frame.midX * zoom,
      y: origin.y + drag.height + card.frame.midY * zoom)
    return keyboard(accessible(face)).gesture(dragging).position(center)
  }

  private var face: some View {
    let caption = card.caption.isEmpty ? card.kind.capitalized : card.caption
    return Text(verbatim: caption + (preview.map { "\n\n" + $0 } ?? ""))
      .font(.system(size: max(8, 15 * zoom))).padding(7 * zoom)
      .frame(
        width: card.frame.width * zoom, height: card.frame.height * zoom,
        alignment: .topLeading
      )
      .clipped().background(.background.opacity(card.kind == "group" ? 0.12 : 1))
      .background(card.shade.opacity(0.08)).overlay(
        RoundedRectangle(cornerRadius: 6).stroke(card.shade, lineWidth: 2)
      )
      .contentShape(Rectangle())
      .onTapGesture { edit() }
  }

  private func accessible(_ view: some View) -> some View {
    view
      .accessibilityAddTraits(.isButton)
      .accessibilityValue(Text(verbatim: "x \(card.x), y \(card.y)"))
      .accessibilityAction { edit() }
      .accessibilityAction(named: Text("Move left")) { nudge(-Self.step, 0) }
      .accessibilityAction(named: Text("Move right")) { nudge(Self.step, 0) }
      .accessibilityAction(named: Text("Move up")) { nudge(0, -Self.step) }
      .accessibilityAction(named: Text("Move down")) { nudge(0, Self.step) }
  }

  @ViewBuilder private func keyboard(_ view: some View) -> some View {
    #if os(macOS)
      view.focusable().onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .return]) {
        press in
        let step = press.modifiers.contains(.shift) ? Self.step * 5 : Self.step
        switch press.key {
        case .leftArrow: nudge(-step, 0)
        case .rightArrow: nudge(step, 0)
        case .upArrow: nudge(0, -step)
        case .downArrow: nudge(0, step)
        default: edit()
        }
        return .handled
      }
    #else
      view
    #endif
  }

  private var dragging: some Gesture {
    DragGesture(minimumDistance: 5, coordinateSpace: .global)
      .updating($drag) { value, state, _ in state = value.translation }
      .onEnded { value in
        move(
          CanvasCard.coordinate(card.frame.minX + value.translation.width / zoom),
          CanvasCard.coordinate(card.frame.minY + value.translation.height / zoom))
      }
  }
}
