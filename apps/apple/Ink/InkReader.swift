import PencilKit
import SwiftUI

struct InkJump: Equatable {
  let id = UUID()
  let fragment: String?
  let source: String?
}

struct InkLocation: Equatable {
  var page = 0
  var point: CGPoint?
  var missing = false
}

extension InkDocument {
  func location(_ fragment: String?) -> InkLocation {
    guard let fragment, !fragment.isEmpty else { return InkLocation() }
    let missing = InkLocation(missing: true)
    guard let value = fragment.removingPercentEncoding else { return missing }
    if value.hasPrefix("^") {
      let id = String(value.dropFirst())
      for (index, page) in pages.enumerated() {
        if let pin = page.pins.first(where: { $0.id == id }) {
          return InkLocation(page: index, point: CGPoint(x: pin.x, y: pin.y))
        }
      }
      return missing
    }
    var fields: [String: String] = [:]
    for part in value.split(separator: "&", omittingEmptySubsequences: false) {
      let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard pair.count == 2, fields.updateValue(String(pair[1]), forKey: String(pair[0])) == nil
      else { return missing }
    }
    guard fields.count == 3, let index = pages.firstIndex(where: { $0.id == fields["page"] }),
      let x = fields["x"].flatMap(Double.init), let y = fields["y"].flatMap(Double.init),
      (pages[index].bounds.minX...pages[index].bounds.maxX).contains(x),
      (pages[index].bounds.minY...pages[index].bounds.maxY).contains(y)
    else { return missing }
    return InkLocation(page: index, point: CGPoint(x: x, y: y))
  }
}

struct InkReader: View {
  @ObservedObject var library: Library
  let root: URL
  let path: String
  let reference: Bool
  @State private var document: InkDocument?
  @State private var issue: String?
  @State private var original: Data?
  @State private var session: InkSession?
  @State private var nextPath: String?
  @State private var untouched = false
  @State private var recognize = false
  @State private var pdf: InkPDF?
  @State private var exporting = false
  @State private var preparing = false
  @State private var confirmTrash = false
  @State private var showingDraft = false
  @State private var archiveDraft = false
  private var pending: Draft? { reference ? nil : library.index.drafts.first { $0.path == path } }
  private var draft: Draft? { showingDraft ? pending : nil }
  private var incompatible: String? { library.index.incompatibleDrawings[path] }
  private var protected: Bool { pending != nil || incompatible != nil }

  @State private var location = InkLocation()
  @State private var viewID = UUID()
  private func startEditing() {
    guard !protected || draft != nil, let document, let original, !reference,
      library.selection == path
    else { return }
    do {
      try SavedPair.requireInkAccess(root, path: path)
      library.noteSheetOpen = true
      library.dirty = true
      session = InkSession(
        disk: VaultDisk(root: root), path: path, bytes: original, document: document,
        index: location.page, draft: draft)
    } catch { library.error = error.localizedDescription }
  }
  private func closed() {
    library.dirty = false
    library.noteSheetOpen = false
    defer {
      nextPath = nil
      untouched = false
    }
    // Done on an unchanged drawing wrote nothing, so the index is current (#125).
    guard !untouched || (nextPath ?? path) != path else { return }
    library.syncGeneration = UUID()
    library.open(root, select: nextPath ?? path)
  }

  private func editor(_ editing: InkSession) -> some View {
    InkEditor(session: editing) { saved in
      nextPath = saved
      untouched = !editing.recovered && !editing.edited && saved == path
      if saved != path {
        library.error = "Original changed. Saved your edits separately in " + saved
      }
      session = nil
    }.tint(.teal)
  }

  private var jump: InkJump? { reference ? nil : library.inkJump }

  var body: some View {
    VStack(spacing: 0) {
      if !reference {
        HStack {
          if let source = jump?.source {
            Button {
              library.navigate(source)
            } label: {
              Label("Back", systemImage: "chevron.left")
            }.help(source)
          }
          Label(path, systemImage: VaultIndex.icon(path)).lineLimit(1).truncationMode(.middle)
          Spacer()
          if document != nil && (!protected || draft != nil) {
            Button(draft == nil ? "Edit" : "Resume draft", systemImage: "pencil") {
              startEditing()
            }
          }
          let backlinks = library.index.backlinks(path)
          Menu {
            ForEach(backlinks, id: \.self) { source in
              Button(source) { library.navigate(source) }
            }
          } label: {
            Label("Backlinks (\(backlinks.count))", systemImage: "link")
          }
          .disabled(backlinks.isEmpty)
          Menu {
            Button("Export PDF…", systemImage: "square.and.arrow.up") {
              guard let document else { return }
              preparing = true
              Task {
                defer { preparing = false }
                do {
                  pdf = try await InkPDF(document: document, index: library.index, path: path)
                  exporting = true
                } catch { library.error = error.localizedDescription }
              }
            }.disabled(preparing)
            Button("Recognize handwriting…", systemImage: "text.viewfinder") { recognize = true }
              .disabled(showingDraft)
            Button("Rename or move…", systemImage: "folder") { library.action = .move }.disabled(
              protected)
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
              confirmTrash = true
            }.disabled(protected)
          } label: {
            Label("Drawing options", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
          }
          .disabled(document == nil)
          .confirmationDialog(
            "Move " + path + " to Trash?", isPresented: $confirmTrash, titleVisibility: .visible
          ) {
            Button("Move to Trash", role: .destructive) {
              guard let original else { return }
              do {
                try SavedPair.requireInkAccess(root, path: path)
                library.perform { [path] disk in
                  try disk.trash(path, expecting: original)
                  return nil
                }
              } catch { library.error = error.localizedDescription }
            }
          } message: {
            Text(
              "Links will keep their current paths. Restore the drawing from Trash to use those paths again."
            )
          }
        }.buttonStyle(.borderless).padding(12).disabled(library.locked)
        Divider()
        if pending != nil {
          HStack {
            Text(
              showingDraft ? "Viewing recovered draft" : "Viewing saved drawing · draft available")
            Spacer()
            Button(showingDraft ? "View saved version" : "View draft") {
              document = nil
              original = nil
              issue = nil
              showingDraft.toggle()
            }
          }.disabled(library.locked).font(.callout).padding(10)
        } else if let incompatible {
          VStack(alignment: .leading) {
            Text(
              "The recovered draft cannot be opened. Archive it to keep a copy and unlock editing.")
            Button("Archive unreadable draft…") { archiveDraft = true }
              .disabled(library.locked)
              .confirmationDialog(
                "Move this draft to local recovery storage?", isPresented: $archiveDraft,
                titleVisibility: .visible
              ) {
                Button("Archive draft") {
                  library.perform { [path] disk in
                    try disk.archiveDrawingDraft(path, expecting: incompatible)
                    return path
                  }
                }
              } message: {
                Text(
                  "The saved drawing will stay unchanged. The archived draft will no longer appear in the editor."
                )
              }
          }.font(.callout).padding(10)
        }
      }
      if let document {
        if !reference, draft == nil, library.index.outdatedRecognition.contains(path) {
          Button(
            "Handwriting search is out of date. Recognize again", systemImage: "text.viewfinder"
          ) {
            recognize = true
          }.font(.callout).padding(8).disabled(library.locked)
        }
        if location.missing {
          Label(
            "Linked location unavailable. Showing the first page.",
            systemImage: "exclamationmark.triangle"
          )
          .font(.callout).padding(8)
        }
        InkPageView(
          library: library, path: path, page: document.pages[location.page], point: location.point
        ) {
          if document.pages.count > 1 {
            Menu {
              ForEach(document.pages.indices, id: \.self) { n in
                Button("Page \(n+1)") {
                  location = InkLocation(page: n)
                  viewID = UUID()
                }
              }
            } label: {
              Text("\(location.page+1) / \(document.pages.count)")
            }
            .accessibilityLabel("Choose page")
          }
        }.id(viewID)
      } else if let issue {
        ContentUnavailableView(
          "Drawing unavailable", systemImage: "doc.badge.ellipsis", description: Text(issue))
      } else {
        ProgressView("Opening drawing…").frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .overlay {
      if preparing { ProgressView("Preparing PDF…").padding().background(.regularMaterial) }
    }
    .fileExporter(
      isPresented: $exporting, document: pdf, contentType: .pdf,
      defaultFilename: ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    ) { result in
      pdf = nil
      if case .failure(let error) = result { library.error = error.localizedDescription }
    }
    .sheet(isPresented: $recognize) {
      if let document, let original {
        InkRecognition(
          document: document, original: original, root: root, path: path, library: library)
      }
    }
    #if os(iOS)
      .fullScreenCover(item: $session, onDismiss: closed, content: editor)
    #else
      .sheet(item: $session, onDismiss: closed) { editing in
        editor(editing).frame(minWidth: 680, idealWidth: 920, minHeight: 540, idealHeight: 760)
      }
    #endif
    .task(id: showingDraft) {
      do {
        let loaded = try await Task.detached(priority: .userInitiated) { [root, path, draft] in
          let bytes: Data
          if let draft {
            bytes = Data(draft.body.utf8)
            do { _ = try inspectInk(data: bytes) } catch Failure.Invalid(let reason) {
              throw VaultIssue(reason)
            }
          } else {
            bytes = try VaultIndex.readDrawing(VaultDisk(root: root).file(path)).data
          }
          return (bytes, try InkDocument.read(bytes))
        }.value
        try Task.checkCancellation()
        viewID = UUID()
        original = loaded.0
        document = loaded.1
        location = loaded.1.location(jump?.fragment)
        if !reference, library.newDrawing == path {
          library.newDrawing = nil
          startEditing()
        }
      } catch is CancellationError {} catch {
        guard !Task.isCancelled else { return }
        issue =
          (error as? LocalizedError)?.errorDescription
          ?? "Unable to read this drawing. Check its format and file availability."
      }
    }
    .onChange(of: jump) { _, request in
      guard let document else { return }
      location = document.location(request?.fragment)
      viewID = UUID()
    }
  }
}

private struct InkPageView<Pages: View>: View {
  @ObservedObject var library: Library
  let path: String
  let page: InkDocument.Page
  let point: CGPoint?
  @ViewBuilder var pages: () -> Pages
  @Environment(\.displayScale) private var displayScale
  @State private var image: CGImage?
  @State private var drawing: PKDrawing?
  @State private var detail: (rect: CGRect, image: CGImage)?
  @State private var failed = false
  @State private var center: CGPoint?
  @State private var zoom: CGFloat?
  @State private var highlight = true
  @GestureState private var drag = CGSize.zero
  @GestureState private var pinch: CGFloat = 1

  var body: some View {
    GeometryReader { geo in
      let size = geo.size
      let fit = max(0.001, min((size.width - 32) / page.width, (size.height - 78) / page.height, 3))
      let initial = point == nil ? fit : max(1.5, fit)
      let scale = min(8, max(fit, (zoom ?? initial) * pinch))
      let focus = center ?? point ?? CGPoint(x: page.bounds.midX, y: page.bounds.midY)
      let x = min(page.bounds.maxX, max(page.bounds.minX, focus.x - drag.width / scale))
      let y = min(page.bounds.maxY, max(page.bounds.minY, focus.y - drag.height / scale))
      let visible = CGRect(
        x: x - size.width / (2 * scale), y: y - size.height / (2 * scale),
        width: size.width / scale, height: size.height / scale
      ).intersection(page.bounds)
      // Typed so older Swift compilers need not choose between Double and CGFloat division.
      let middle: CGFloat = max(0, size.height - 46) / 2
      VStack(spacing: 0) {
        ZStack {
          Color.secondary.opacity(0.09)
          if failed {
            ContentUnavailableView("Cannot render page", systemImage: "exclamationmark.triangle")
          } else if let image {
            sheet(image, scale: scale)
              .position(
                x: size.width / 2 + (page.bounds.midX - x) * scale,
                y: middle + (page.bounds.midY - y) * scale)
          } else {
            ProgressView()
          }
        }
        .contentShape(Rectangle()).clipped()
        .task(id: InkViewport(rect: visible, scale: scale * displayScale, ready: image != nil)) {
          guard let drawing, scale * displayScale > page.previewScale, !visible.isEmpty
          else {
            detail = nil
            return
          }
          // Keep the preview under a crisp crop while the user pans or pinches.
          do {
            try await Task.sleep(for: .milliseconds(120))
            let resolution = scale * displayScale
            let crop = try await Task.detached(priority: .userInitiated) {
              try InkDocument.Page.bitmap(drawing, rect: visible, scale: resolution)
            }.value
            try Task.checkCancellation()
            detail = (visible, crop)
          } catch {
            // The full-page preview stays visible.
          }
        }
        .simultaneousGesture(
          DragGesture().updating($drag) { v, state, _ in state = v.translation }
            .onEnded { v in
              center = CGPoint(
                x: min(
                  page.bounds.maxX, max(page.bounds.minX, focus.x - v.translation.width / scale)),
                y: min(
                  page.bounds.maxY, max(page.bounds.minY, focus.y - v.translation.height / scale)))
            }
        )
        .simultaneousGesture(
          MagnifyGesture().updating($pinch) { v, state, _ in state = v.magnification }
            .onEnded { v in zoom = min(8, max(fit, (zoom ?? initial) * v.magnification)) })
        Divider()
        HStack(spacing: 12) {
          pages()
          Spacer()
          Button {
            zoom = max(fit, scale / 1.4)
          } label: {
            Label("Zoom out", systemImage: "minus.magnifyingglass")
          }
          .disabled(scale <= fit)
          Button("Fit") {
            zoom = fit
            center = CGPoint(x: page.bounds.midX, y: page.bounds.midY)
          }.labelStyle(.titleOnly)
          Button {
            zoom = min(8, scale * 1.4)
          } label: {
            Label("Zoom in", systemImage: "plus.magnifyingglass")
          }
          .disabled(scale >= 8)
        }.buttonStyle(.borderless).labelStyle(.iconOnly).padding(.horizontal, 12).frame(height: 45)
      }
    }
    .task {
      do {
        let preview = try await Task.detached(priority: .userInitiated) { [page] in
          try page.preview()
        }.value
        try Task.checkCancellation()
        drawing = preview.drawing
        image = preview.image
        if point != nil {
          try await Task.sleep(for: .seconds(2))
          withAnimation { highlight = false }
        }
      } catch is CancellationError {} catch { failed = true }
    }
  }

  private func sheet(_ bitmap: CGImage, scale: CGFloat) -> some View {
    ZStack(alignment: .topLeading) {
      InkPaper(
        template: page.paperTemplate, scale: scale,
        origin: CGPoint(x: page.bounds.minX * scale, y: page.bounds.minY * scale)
      ).shadow(radius: 3, y: 1)
      Image(decorative: bitmap, scale: 1).resizable()
      if let detail {
        Image(decorative: detail.image, scale: 1).resizable()
          .background(
            InkPaper(
              template: page.paperTemplate, scale: scale,
              origin: CGPoint(x: detail.rect.minX * scale, y: detail.rect.minY * scale))
          )
          .frame(width: detail.rect.width * scale, height: detail.rect.height * scale)
          .offset(
            x: (detail.rect.minX - page.bounds.minX) * scale,
            y: (detail.rect.minY - page.bounds.minY) * scale)
      }
      ForEach(page.boxes, id: \.id) { box in
        let line =
          box.markdown == true
          ? ReadingLine(box.text, index: library.index, path: path, includeNotes: true) : nil
        Text(line?.text ?? AttributedString(box.text))
          .environment(
            \.openURL,
            OpenURLAction { url in
              guard let target = line?.drawings[url] else { return .discarded }
              library.navigate(target.path, fragment: target.fragment)
              return .handled
            }
          ).font(.system(size: box.fontSize * scale))
          .foregroundStyle(.black).textSelection(.enabled)
          .frame(width: box.width * scale, height: box.height * scale, alignment: .topLeading)
          .clipped().offset(
            x: (box.x - page.bounds.minX) * scale, y: (box.y - page.bounds.minY) * scale)
      }
      if let point, highlight {
        Circle().fill(.yellow.opacity(0.35)).overlay(Circle().stroke(.orange, lineWidth: 3))
          .frame(width: 38, height: 38).position(
            x: (point.x - page.bounds.minX) * scale, y: (point.y - page.bounds.minY) * scale
          )
          .allowsHitTesting(false)
      }
    }.frame(width: page.width * scale, height: page.height * scale)
  }
}

private struct InkViewport: Equatable {
  let rect: CGRect
  let scale: CGFloat
  let ready: Bool
}

extension InkDocument.Page {
  var previewScale: CGFloat { min(3, 2048 / max(width, height)) }

  func preview() throws -> (drawing: PKDrawing, image: CGImage) {
    let drawing = PKDrawing(strokes: try strokes.map { try $0.pencilStroke() })
    return (drawing, try Self.bitmap(drawing, rect: bounds, scale: previewScale))
  }

  /// Every off-screen ink render (reader, Mac patches, PDF export, recognition)
  /// goes through here. Pages are white paper, so pin a light appearance as the
  /// editor canvas does; otherwise PencilKit adapts black ink to white in Dark Mode.
  static func bitmap(_ drawing: PKDrawing, rect: CGRect, scale: CGFloat) throws -> CGImage {
    let scale = min(scale, 4096 / max(rect.width, rect.height))
    #if os(macOS)
      var rendered: NSImage?
      if let light = NSAppearance(named: .aqua) {
        light.performAsCurrentDrawingAppearance { rendered = drawing.image(from: rect, scale: scale) }
      }
    #else
      var rendered: UIImage?
      UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
        rendered = drawing.image(from: rect, scale: scale)
      }
    #endif
    guard let raster = rendered else { throw InkError.invalid }
    #if os(macOS)
      let cg = raster.cgImage(forProposedRect: nil, context: nil, hints: nil)
    #else
      let cg = raster.cgImage
    #endif
    guard let cg else { throw InkError.invalid }
    return cg
  }
}
