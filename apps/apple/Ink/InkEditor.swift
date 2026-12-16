import PhotosUI
import SwiftUI

#if os(macOS)
  private typealias InkFont = NSFont
#else
  private typealias InkFont = UIFont
#endif

private func copyInkLink(_ text: String) {
  #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  #else
    UIPasteboard.general.string = text
  #endif
}

struct InkEditor: View {
  @ObservedObject var session: InkSession
  @ObservedObject var library: Library
  @StateObject private var recorder = NoteRecorder()
  @State private var photo: PhotosPickerItem?
  @State private var pendingPhoto: (Data, CGSize)?
  @AppStorage("inkPenWidth") private var penWidth = 3.0
  @AppStorage("inkMarkerWidth") private var markerWidth = 18.0
  let finish: (String) -> Void
  @Environment(\.scenePhase) private var scene
  @State private var mode = InkMode.pen
  @State private var finger = false
  @State private var textBox: InkDocument.Box?
  @State private var pin: InkDocument.Pin?
  @State private var failedPin: InkDocument.Pin?
  @State private var coordinate: String?
  @State private var lookingUp = false
  @State private var discard = false
  @State private var pendingClose = false
  @State private var penColor: InkColor = .black
  @State private var markerColor: InkColor = .systemYellow
  private var page: InkDocument.Page { session.current.page }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        tools
        if recorder.active {
          RecordingBar(recorder: recorder, insert: insertRecording)
        }
        if pendingPhoto != nil {
          HStack {
            Text("Tap the page to place your photo.").font(.caption)
            Button("Cancel") { pendingPhoto = nil }
          }
        }
        Divider()
        InkCanvas(
          session: session, mode: mode, thickness: mode == .marker ? markerWidth : penWidth,
          index: library.index, color: mode == .marker ? markerColor : penColor,
          finger: finger, revision: session.canvasRevision, tap: editText, pin: choosePin
        )
        .padding(8).background(Color.secondary.opacity(0.1))
        Divider()
        HStack {
          VStack(alignment: .leading) {
            Text(session.status).font(.caption).foregroundStyle(.secondary)
            if !session.previewStatus.isEmpty {
              Text(session.previewStatus).font(.caption).foregroundStyle(.teal)
            }
          }
          Spacer()
          Button("Undo", systemImage: "arrow.uturn.backward") { session.undo() }
            .disabled(!session.canUndo).keyboardShortcut("z", modifiers: .command)
          Button("Redo", systemImage: "arrow.uturn.forward") { session.redo() }
            .disabled(!session.canRedo).keyboardShortcut("z", modifiers: [.shift, .command])
          if session.together == nil && page.isInfinite && session.current.document.pages.count == 1
          {
            Menu("Paper template", systemImage: "square.grid.3x3") { paperPicker }
          } else {
            pageMenu
          }
        }.labelStyle(.iconOnly).padding(12)
      }
      .navigationTitle(
        ((session.path as NSString).lastPathComponent as NSString).deletingPathExtension
      )

      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        if session.together != nil {
          ToolbarItem(placement: .confirmationAction) {
            Button("Done") {
              Task {
                do {
                  try await session.finishTogether()
                  finish(session.path)
                } catch let error as VaultIssue {
                  session.issue = error.localizedDescription
                } catch { pendingClose = true }
              }
            }.keyboardShortcut("s")
          }
        } else {
          ToolbarItem(placement: .cancellationAction) {
            Button(session.dirty ? (session.recovered ? "Close" : "Discard") : "Done") {
              if session.dirty { discard = true } else { finish(session.path) }
            }.disabled(recorder.active)
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") { save() }.disabled(!session.dirty || recorder.active).keyboardShortcut(
              "s")
          }
        }
      }
      .confirmationDialog(
        "Some changes may still be pending.", isPresented: $pendingClose,
        titleVisibility: .visible
      ) {
        Button("Keep local draft and close") {
          Task {
            do {
              try await session.finishTogether(keepingDraft: true)
              finish(session.path)
            } catch { session.issue = error.localizedDescription }
          }
        }
        Button("Continue drawing", role: .cancel) {}
      } message: {
        Text(
          "Published strokes stay in the vault. Resume the draft later to save any remaining changes."
        )
      }
      .confirmationDialog(
        session.recovered ? "Close recovered drawing?" : "Discard unsaved edits?",
        isPresented: $discard, titleVisibility: .visible
      ) {
        if session.recovered {
          Button("Keep draft and close") {
            do {
              try session.flush()
              finish(session.path)
            } catch { session.issue = error.localizedDescription }
          }
        }
        Button(session.recovered ? "Delete recovered draft" : "Discard", role: .destructive) {
          do {
            try session.discard()
            finish(session.path)
          } catch { session.issue = error.localizedDescription }
        }
      }
      .confirmationDialog(
        "Link to this location",
        isPresented: Binding(get: { pin != nil }, set: { if !$0 { pin = nil } }),
        titleVisibility: .visible, presenting: pin
      ) { item in
        Button("Save and copy link to here") {
          if !page.pins.contains(where: { $0.id == item.id }) {
            guard session.edit({ $0.page.pins.append(item) }) else { return }
          }
          save(pin: item)
        }.disabled(recorder.active)
        Button("Copy fixed coordinates") { copyCoordinate(item) }.disabled(coordinate == nil)
      } message: { _ in
        Text(
          coordinate == nil
            ? "Save the page first to link to this location."
            : "A pin can be moved later. A coordinate link always opens the same spot.")
      }
      .alert(
        "Pin was not saved",
        isPresented: Binding(get: { failedPin != nil }, set: { if !$0 { failedPin = nil } }),
        presenting: failedPin
      ) { item in
        Button("Retry save") {
          session.issue = nil
          save(pin: item)
        }
        if coordinate != nil {
          Button("Copy fixed coordinates") {
            session.issue = nil
            copyCoordinate(item)
          }
        }
        Button("Cancel", role: .cancel) { session.issue = nil }
      } message: { _ in
        Text(session.issue ?? "Try saving again.")
      }
      .sheet(item: $textBox) { box in
        if let target = box.media(in: library.index, from: session.path) {
          VStack(spacing: 16) {
            if VaultIndex.isImage(target) {
              InkPhoto(disk: session.disk, path: target).frame(maxHeight: 300)
              HStack {
                ForEach([160, 320, 480], id: \.self) { length in
                  Button("\(length) pt") {
                    let scale = min(
                      Double(length) / max(box.width, box.height),
                      page.editorSize.width / box.width, page.editorSize.height / box.height)
                    session.updateBox(box.id) {
                      $0.width *= scale
                      $0.height *= scale
                      let origin = page.clamped(
                        CGPoint(x: box.x, y: box.y),
                        size: CGSize(width: $0.width, height: $0.height))
                      $0.x = origin.x
                      $0.y = origin.y
                    }
                    textBox = nil
                  }
                }
              }
            } else {
              RecordingPlayer(disk: session.disk, path: target)
            }
            Button("Remove from page", role: .destructive) {
              session.removeBox(box.id)
              textBox = nil
            }
            Button("Done") { textBox = nil }
          }.padding().frame(minWidth: 280, minHeight: 160).presentationDetents([.medium, .large])
        } else {
          InkTextEditor(session: session, box: box).presentationDetents([.medium, .large])
        }
      }
      .alert(
        "Drawing",
        isPresented: Binding(
          get: { session.issue != nil && textBox == nil && failedPin == nil },
          set: { if !$0 { session.issue = nil } })
      ) {
        Button("OK") {}
      } message: {
        Text(session.issue ?? "")
      }
    }
    .task(id: scene) {
      if scene == .active { await session.runTogether() }
    }
    .task(id: scene) {
      if scene == .active { await session.together?.presence.run(session) }
    }
    .task(id: photo) {
      guard let photo else { return }
      do {
        guard let data = try await photo.loadTransferable(type: Data.self) else {
          throw VaultIssue("Couldn’t load this photo.")
        }
        let prepared = try await Task.detached { try NotePhoto.prepare(data) }.value
        guard !Task.isCancelled else { return }
        mode = .text
        pendingPhoto = prepared
      } catch { if !Task.isCancelled { session.issue = error.localizedDescription } }
      if !Task.isCancelled { self.photo = nil }
    }
    .onChange(of: recorder.issue) { _, issue in
      if let issue {
        session.issue = issue
        recorder.issue = nil
      }
    }
    .onAppear {
      if session.together == nil { recorder.observe(session.disk, path: session.path) }
    }
    .onDisappear {
      recorder.close()
      session.stopPreview()
    }
    .interactiveDismissDisabled()
    .disabled(session.saving || session.closingTogether || lookingUp)
    .overlay {
      if session.saving || session.closingTogether || lookingUp {
        ProgressView(lookingUp ? "Checking location…" : "Saving…").padding().background(
          .regularMaterial, in: RoundedRectangle(cornerRadius: 12))
      }
    }
    .onChange(of: scene) { previous, phase in
      if previous == .active && phase != .active {
        session.stopPreview()
        #if os(iOS)
          let lease = DraftBackgroundTime()
          Task {
            await session.flushOnInactive()
            lease.end()
          }
        #else
          Task { await session.flushOnInactive() }
        #endif
      }
    }
    .onDisappear { flush() }
  }

  private var paperPicker: some View {
    Picker(
      "Paper template",
      selection: Binding(
        get: { page.paperTemplate ?? .blank },
        set: { value in session.edit { $0.page.paperTemplate = value } }
      )
    ) {
      ForEach(InkDocument.Paper.allCases, id: \.self) { paper in
        Text(paper.title).tag(paper)
      }
    }.pickerStyle(.inline)
  }

  private var pageMenu: some View {
    Menu {
      if session.together == nil {
        Menu("Paper template", systemImage: "square.grid.3x3") { paperPicker }
        Divider()
      }
      ForEach(session.current.document.pages.indices, id: \.self) { i in
        Button("Page \(i+1)") { session.select(i) }
      }
      if session.together == nil {
        Divider()
        if !page.isInfinite {
          Button("Extend paper", systemImage: "arrow.down.to.line") {
            session.edit(resetCanvas: true) {
              $0.page.height = min(InkDocument.Page.limit, $0.page.height + 1024)
            }
          }.disabled(page.height >= InkDocument.Page.limit)
        }
        Button("Move page earlier") { session.movePage(-1) }.disabled(session.current.index == 0)
        Button("Move page later") { session.movePage(1) }
          .disabled(session.current.index + 1 == session.current.document.pages.count)
        if !page.isInfinite {
          Button("Add page", systemImage: "plus") {
            session.edit(resetCanvas: true) {
              $0.document.pages.append(.blank(paper: page.paperTemplate))
              $0.index = $0.document.pages.count - 1
            }
          }.disabled(session.current.document.pages.count >= 256)
        }
      }
    } label: {
      Text("\(session.current.index+1) / \(session.current.document.pages.count)")
        .monospacedDigit()
    }
    .accessibilityLabel("Pages")
  }

  private var tools: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 4) {
        if let presence = session.together?.presence {
          InkParticipants(presence: presence, pages: session.current.document.pages)
        }
        ForEach(session.together == nil ? InkMode.allCases : [.pen, .marker], id: \.self) { tool in
          Button {
            pendingPhoto = nil
            mode = tool
          } label: {
            VStack(spacing: 3) {
              Image(systemName: tool.symbol).font(.title3)
              Text(tool.rawValue).font(.caption)
            }.frame(minWidth: 48, minHeight: 46)
              .background(
                mode == tool ? Color.teal.opacity(0.18) : .clear,
                in: RoundedRectangle(cornerRadius: 9))
          }.accessibilityAddTraits(mode == tool ? .isSelected : [])
        }
        Divider()
        if mode == .pen || mode == .marker {
          Menu {
            Picker("Line thickness", selection: mode == .pen ? $penWidth : $markerWidth) {
              ForEach(mode == .pen ? [1, 2, 3, 5, 8] : [6, 12, 18, 24, 32], id: \.self) { width in
                Text("\(width) pt").tag(Double(width))
              }
            }
          } label: {
            Label(
              "\(Int(mode == .pen ? penWidth : markerWidth)) pt",
              systemImage: "line.3.horizontal.decrease")
          }.accessibilityLabel("Line thickness").help("Line thickness")
          Menu {
            ForEach(["Black", "Blue", "Red", "Green", "Yellow", "Purple"], id: \.self) { name in
              Button(name) {
                let choice: InkColor =
                  [
                    "Black": .black, "Blue": .systemBlue, "Red": .systemRed,
                    "Green": .systemGreen, "Yellow": .systemYellow, "Purple": .systemPurple,
                  ][name] ?? .black
                if mode == .pen { penColor = choice } else { markerColor = choice }
              }
            }
          } label: {
            Circle().fill(Color(mode == .pen ? penColor : markerColor))
              .overlay(Circle().stroke(.gray)).frame(width: 24, height: 24).padding(9)
          }.accessibilityLabel("Ink color")
        }
        if session.together == nil {
          PhotosPicker(selection: $photo, matching: .images) {
            Label("Photo", systemImage: "photo")
          }
          Button("Record audio", systemImage: "mic") {
            recorder.start(session.disk, path: session.path)
          }
          .disabled(recorder.active)
        }
        #if os(iOS)
          Toggle(isOn: $finger) { Label("Finger drawing", systemImage: "hand.draw") }
            .labelStyle(.iconOnly).toggleStyle(.button).help("Draw with a finger")
        #endif
      }.padding(.horizontal, 8).padding(.vertical, 4)
    }.fixedSize(horizontal: false, vertical: true)
  }

  private var recordingPoint: CGPoint {
    var origin = CGPoint(x: 24, y: 24)
    let boxes = page.boxes.compactMap { box -> CGRect? in
      guard let target = box.media(in: library.index, from: session.path),
        VaultIndex.isAudio(target)
      else { return nil }
      return CGRect(x: box.x, y: box.y, width: box.width, height: box.height)
    }
    for rect in boxes.sorted(by: { $0.minY < $1.minY }) {
      if rect.intersects(CGRect(origin: origin, size: CGSize(width: 210, height: 44))) {
        origin.y = rect.maxY + 8
      }
    }
    return origin
  }

  private func insertRecording(_ clip: RecordingClip) throws {
    try SavedPair.requireInkAccess(session.disk.root, path: session.path)
    var addedID: String?
    let wasDirty = session.dirty
    do {
      let asset = try clip.install(in: session.disk, beside: session.path) { embed in
        if !session.current.document.pages.contains(where: {
          $0.boxes.contains { $0.text == embed }
        }) {
          addedID = try placeMedia(embed, size: CGSize(width: 210, height: 44), at: recordingPoint)
        }
        try session.flush()
      }
      library.index.addAsset(asset)
    } catch {
      if let addedID { session.rollbackAddedBox(addedID, previouslyDirty: wasDirty) }
      throw error
    }
  }

  private func placeMedia(_ embed: String, size: CGSize, at point: CGPoint) throws -> String {
    let scale = min(1, page.editorSize.width / size.width, page.editorSize.height / size.height)
    let fitted = CGSize(width: size.width * scale, height: size.height * scale)
    let origin = page.clamped(point, size: fitted)
    let box = InkDocument.Box(
      id: UUID().uuidString,
      text: embed, markdown: true,
      x: origin.x, y: origin.y, width: fitted.width, height: fitted.height, fontSize: 18)
    if session.edit({ $0.page.boxes.append(box) }) {
      mode = .text
      return box.id
    } else {
      throw VaultIssue(session.issue ?? "Couldn’t place this attachment.")
    }
  }

  private func editText(_ p: CGPoint, _ id: String?) {
    if let (data, size) = pendingPhoto {
      do {
        try SavedPair.requireInkAccess(session.disk.root, path: session.path)
        let asset = try session.disk.addMedia(data, beside: session.path, audio: false)
        library.index.addAsset(asset)
        _ = try placeMedia("![[" + (asset as NSString).lastPathComponent + "]]", size: size, at: p)
        if scene != .active { try session.flush() }
        pendingPhoto = nil
      } catch { session.issue = error.localizedDescription }
      return
    }
    if let id {
      textBox = page.boxes.first { $0.id == id }
      return
    }
    let width = min(260, page.editorSize.width)
    let height = min(120, page.editorSize.height)
    let origin = page.clamped(p, size: CGSize(width: width, height: height))
    let box = InkDocument.Box(
      id: UUID().uuidString, text: "", x: origin.x,
      y: origin.y, width: width, height: height,
      fontSize: 20)
    textBox = box
  }
  private func choosePin(_ p: CGPoint, _ id: String?) {
    let item =
      page.pins.first(where: { $0.id == id })
      ?? .init(
        id: UUID().uuidString, x: page.clamped(p).x,
        y: page.clamped(p).y)
    Task {
      await checkCoordinate(item)
      pin = item
    }
  }

  private func checkCoordinate(_ item: InkDocument.Pin) async {
    lookingUp = true
    defer { lookingUp = false }
    coordinate = await Task.detached(priority: .userInitiated) {
      [disk = session.disk, path = session.path, id = page.id] in
      try? disk.fixedLink(path: path, pageID: id, pin: item)
    }.value
  }

  private func copyCoordinate(_ item: InkDocument.Pin) {
    Task {
      await checkCoordinate(item)
      guard let coordinate else {
        session.issue = "This location is no longer on the saved page."
        return
      }
      copyInkLink(coordinate)
      session.status = "Coordinate link copied"
    }
  }
  private func flush() {
    do { try session.flush() } catch { session.issue = error.localizedDescription }
  }
  private func save(pin: InkDocument.Pin? = nil) {
    Task {
      do {
        let target = try await session.save()
        if let pin { copyInkLink(InkLink.wiki(target, fragment: "^" + pin.id)) }
        finish(target)
      } catch {
        if let pin {
          await checkCoordinate(pin)
          failedPin = pin
        }
        session.issue = error.localizedDescription
      }
    }
  }
}

extension InkDocument.Box: Identifiable {}

private struct InkTextEditor: View {
  @ObservedObject var session: InkSession
  @State var box: InkDocument.Box
  @Environment(\.dismiss) private var dismiss
  @FocusState private var focus: Bool
  @State private var editing = false
  @State private var removed = false
  @State private var isNew: Bool
  @State private var previouslyDirty: Bool

  init(session: InkSession, box: InkDocument.Box) {
    self.session = session
    _box = State(initialValue: box)
    _isNew = State(initialValue: !session.current.page.boxes.contains { $0.id == box.id })
    _previouslyDirty = State(initialValue: session.dirty)
  }

  // Empty taps are ephemeral. Once inserted, a box may only be updated by
  // its ID, so a late text event cannot recreate a deleted box.
  private func apply(_ next: InkDocument.Box) {
    guard !removed else { return }
    if isNew && !editing {
      if next.text.isEmpty {
        box = next
        return
      }
      guard session.edit({ $0.page.boxes.append(next) }) else { return }
    } else {
      guard session.updateBox(box.id, coalesce: editing, { $0 = next }) else { return }
    }
    editing = true
    box = next
  }

  var body: some View {
    NavigationStack {
      VStack {
        Toggle(
          "Markdown",
          isOn: Binding(
            get: { box.markdown == true },
            set: {
              var next = box
              next.markdown = $0
              apply(next)
            })
        ).padding(.horizontal)
        TextEditor(
          text: Binding(
            get: { box.text },
            set: { text in
              guard text.utf8.count <= 65536 else {
                session.issue = "Each text box can hold up to 65,536 UTF-8 bytes."
                return
              }
              var next = box
              next.text = text
              let height = session.current.page.editorSize.height
              let size = (text as NSString).boundingRect(
                with: CGSize(width: box.width, height: height),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: InkFont.systemFont(ofSize: box.fontSize)], context: nil)
              next.height = min(height, max(box.fontSize * 1.5, ceil(size.height) + 4))
              next.y = min(box.y, session.current.page.editorBounds.maxY - next.height)
              apply(next)
            })
        ).focused($focus).padding().frame(minWidth: 240, minHeight: 120)
        Button("Delete text box", role: .destructive) {
          removed = true
          session.removeBox(box.id)
          dismiss()
        }.padding()
      }.navigationTitle("Text box")
        #if os(iOS)
          .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { Button("Done") { dismiss() } }
        .onAppear { focus = true }
        .onDisappear {
          removed = true
          if isNew && editing && box.text.isEmpty {
            session.abandonEmptyBox(box.id, previouslyDirty: previouslyDirty)
          }
        }
        .alert(
          "Text box",
          isPresented: Binding(
            get: { session.issue != nil }, set: { if !$0 { session.issue = nil } })
        ) {
          Button("OK") {}
        } message: {
          Text(session.issue ?? "")
        }
    }
  }
}

#if os(iOS)
  @MainActor final class DraftBackgroundTime {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    init() {
      identifier = UIApplication.shared.beginBackgroundTask(withName: "Save note draft") {
        [weak self] in
        self?.end()
      }
    }
    func end() {
      guard identifier != .invalid else { return }
      UIApplication.shared.endBackgroundTask(identifier)
      identifier = .invalid
    }
  }
#endif
