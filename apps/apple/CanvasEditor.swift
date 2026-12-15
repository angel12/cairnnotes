import SwiftUI

func collectionError(_ error: Error) -> String {
  if case Failure.Invalid(let reason) = error { return reason }
  return error.localizedDescription
}

struct CanvasBuffer {
  let file: NoteFile
  private(set) var original: Data
  private(set) var source: String
  private(set) var scene: CanvasScene
  var dirty: Bool { !source.utf8.elementsEqual(original) }

  init(file: NoteFile) throws {
    self.file = file
    original = try file.read()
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
  mutating func save() throws {
    guard dirty else { return }
    let bytes = Data(source.utf8)
    try file.replace(bytes, expecting: original)
    original = bytes
  }
}

extension CanvasCard {
  fileprivate var frame: CGRect {
    CGRect(x: Int(x), y: Int(y), width: Int(width), height: Int(height))
  }
  fileprivate var shade: Color {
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
  var target = ""
  var label = ""
  init(_ card: CanvasCard?) {
    existing = card != nil
    id =
      card?.id
      ?? String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
    kind = card?.kind ?? "text"
    value = card?.caption ?? ""
    width = card?.width ?? 250
    height = card?.height ?? 160
  }
}

struct BoardView: View {
  @ObservedObject var library: Library
  let root: URL
  let path: String
  @Environment(\.dismiss) var dismiss
  @State private var buffer: CanvasBuffer?
  @State private var failure: String?
  @State private var edit: CardForm?
  @State private var offset = CGSize.zero
  @GestureState private var pan = CGSize.zero
  @State private var zoom: CGFloat = 1.0
  @State private var dragID: String?
  @State private var translation = CGSize.zero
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
            ForEach(scene.cards, id: \.id) { card in
              cardView(card, size: geo.size)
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
          Button("Card", systemImage: "plus.rectangle") { edit = CardForm(nil) }
          Menu("Cards", systemImage: "list.bullet") {
            ForEach(scene.cards, id: \.id) { card in
              Button(String(card.caption.prefix(32)) + " · " + String(card.id.prefix(6))) {
                edit = CardForm(card)
              }
            }
          }.disabled(scene.cards.isEmpty)
          Spacer()
          Text(dirty ? "Unsaved · Save before quitting" : status).font(.caption).lineLimit(2)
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
      .task { load() }
      .sheet(item: $edit) { form in
        CardEditor(form: form, scene: buffer?.scene, commit: apply)
      }
      .confirmationDialog(
        "Discard canvas changes?", isPresented: $discard, titleVisibility: .visible
      ) {
        Button("Discard", role: .destructive) { load() }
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
  private func cardView(_ card: CanvasCard, size: CGSize) -> some View {
    let shift = card.id == dragID ? translation : .zero
    let origin = CGPoint(
      x: size.width / 2 + offset.width + pan.width + shift.width,
      y: size.height / 2 + offset.height + pan.height + shift.height)
    let center = CGPoint(x: origin.x + card.frame.midX * zoom, y: origin.y + card.frame.midY * zoom)
    return
      Text(verbatim: card.caption.isEmpty ? card.kind.capitalized : card.caption)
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
      .onTapGesture { edit = CardForm(card) }
      .accessibilityAddTraits(.isButton)
      .accessibilityAction { edit = CardForm(card) }
      .gesture(
        DragGesture(minimumDistance: 5, coordinateSpace: .global).onChanged { value in
          dragID = card.id
          translation = value.translation
        }.onEnded { value in
          dragID = nil
          translation = .zero
          apply(
            .move(
              id: card.id,
              x: coordinate(card.frame.minX + value.translation.width / zoom),
              y: coordinate(card.frame.minY + value.translation.height / zoom)))
        }
      )
      .position(center)
  }
  private func coordinate(_ n: CGFloat) -> Int32 {
    Int32(max(-10_000_000, min(10_000_000, n.rounded())))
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
      context.stroke(line, with: .color(.secondary), lineWidth: max(2, 1 / zoom))
      context.draw(
        Text(wire.label).font(.caption),
        at: CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2 - 10))
    }
  }
  private func load() {
    do {
      buffer = try CanvasBuffer(file: VaultDisk(root: root).file(path))
      status = "Drag to move · Tap to edit"
    } catch { failure = collectionError(error) }
  }
  private func apply(_ change: CanvasChange) {
    do {
      if case .insert(let id, let kind, let content, _, _) = change {
        try buffer?.apply(
          .insert(
            id: id, kind: kind, content: content, x: coordinate(-offset.width / zoom - 125),
            y: coordinate(-offset.height / zoom - 80)))
      } else {
        try buffer?.apply(change)
      }
    } catch { failure = collectionError(error) }
  }
  private func save() {
    do {
      try buffer?.save()
      library.syncGeneration = UUID()
      status = "Saved"
    } catch NoteError.changed { conflict = true } catch { failure = collectionError(error) }
  }
  private func copy() {
    guard let buffer else { return }
    do {
      let name =
        (path as NSString).deletingPathExtension + " recovered " + UUID().uuidString + ".canvas"
      try VaultDisk(root: root).installNew(name, data: Data(buffer.source.utf8))
      library.index.addAsset(name)
      library.syncGeneration = UUID()
      dismiss()
    } catch { failure = collectionError(error) }
  }
}

private struct CardEditor: View {
  @State var form: CardForm
  let scene: CanvasScene?
  let commit: (CanvasChange) -> Void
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
        }
        if form.existing, let scene {
          Section("Outgoing connections") {
            ForEach(scene.wires.filter { $0.source == form.id }, id: \.id) { wire in
              Button(
                "Remove → " + (scene.cards.first { $0.id == wire.target }?.caption ?? wire.target),
                role: .destructive
              ) {
                commit(.remove(id: wire.id))
                dismiss()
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
            commit(.remove(id: form.id))
            dismiss()
          }
        }
      }.formStyle(.grouped).navigationTitle("Canvas card")
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
          ToolbarItem(placement: .confirmationAction) {
            Button("Apply") {
              if form.existing {
                commit(
                  .update(id: form.id, content: form.value, width: form.width, height: form.height))
                if !form.target.isEmpty {
                  commit(
                    .connect(
                      id: String(UUID().uuidString.prefix(18)).replacingOccurrences(
                        of: "-", with: ""
                      ).lowercased(), source: form.id, target: form.target, label: form.label))
                }
              } else {
                commit(.insert(id: form.id, kind: form.kind, content: form.value, x: 0, y: 0))
              }
              dismiss()
            }.disabled(
              !(1...50000).contains(form.width) || !(1...50000).contains(form.height)
                || (["link", "file"].contains(form.kind)
                  && form.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            )
          }
        }
    }.frame(minWidth: 300, idealWidth: 480, minHeight: 350)
  }
}
