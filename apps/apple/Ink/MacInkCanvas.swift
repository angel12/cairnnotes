#if os(macOS)
  import PencilKit
  import SwiftUI

  extension InkDocument.Stroke {
    func hit(_ point: CGPoint) -> Bool {
      guard let stroke = try? pencilStroke() else { return false }
      let radius = tool == .marker ? 14.0 : 7.0
      for sample in stroke.path.interpolatedPoints(by: .distance(3)) {
        let position = sample.location.applying(stroke.transform)
        if hypot(position.x - point.x, position.y - point.y) <= radius { return true }
      }
      return false
    }

    static func pointer(_ points: [CGPoint], color: NSColor, marker: Bool) throws -> Self {
      guard let first = points.first else { throw InkError.invalid }
      let width = marker ? 18.0 : 3.0
      let samples = (points.count == 1 ? [first, first] : points).enumerated().map { i, p in
        PKStrokePoint(
          location: p, timeOffset: Double(i) / 120,
          size: CGSize(width: width, height: width), opacity: marker ? 0.45 : 1,
          force: 1, azimuth: 0, altitude: .pi / 2, secondaryScale: 1)
      }
      let stroke = PKStroke(
        ink: PKInk(marker ? .marker : .pen, color: color),
        path: PKStrokePath(controlPoints: samples, creationDate: Date()))
      return try Self(stroke, id: UUID().uuidString)
    }
  }

  extension InkDocument.Page {
    func hitStroke(_ point: CGPoint, cachedBounds: [CGRect]?) -> Int? {
      strokes.indices.last { i in
        let bounds = cachedBounds?[i] ?? (try? strokes[i].pencilStroke().renderBounds)
        return bounds?.insetBy(dx: -7, dy: -7).contains(point) == true && strokes[i].hit(point)
      }
    }
  }

  // Keep pointer samples outside the page view so a mouse move only
  // redraws the live path. The session receives one edit at mouse-up.
  @MainActor final class InkPointer: ObservableObject {
    @Published private(set) var line = Path()
    private(set) var samples: [CGPoint] = []
    func append(_ point: CGPoint) {
      guard samples.count < 65536 else { return }
      if samples.isEmpty { line.move(to: point) } else { line.addLine(to: point) }
      samples.append(point)
    }
    func clear() {
      samples.removeAll(keepingCapacity: true)
      line = Path()
    }
    func requireFinished() throws {
      if !samples.isEmpty { throw VaultIssue("Finish the current stroke before saving.") }
    }
  }

  private struct LiveInk: View {
    @ObservedObject var pointer: InkPointer
    let marker: Bool
    let color: NSColor
    var body: some View {
      pointer.line.stroke(
        Color(nsColor: color).opacity(marker ? 0.45 : 1),
        style: StrokeStyle(lineWidth: marker ? 18 : 3, lineCap: .round, lineJoin: .round))
    }
  }

  struct InkPatch: Identifiable {
    let id = UUID()
    let pageID: String
    let rect: CGRect
    let image: CGImage
    // Repaint intersections in layer order. Clearing the old bounds alone
    // would also erase any crossing strokes in the preview.
    init?(page: InkDocument.Page, dirty: CGRect, cached: [String: CGRect]) throws {
      pageID = page.id
      rect = dirty.insetBy(dx: -4, dy: -4).integral.intersection(page.bounds)
      guard !rect.isEmpty else { return nil }
      var visible: [PKStroke] = []
      for item in page.strokes {
        if let bounds = cached[item.id], !bounds.intersects(rect) { continue }
        let stroke = try item.pencilStroke()
        if stroke.renderBounds.intersects(rect) { visible.append(stroke) }
      }
      image = try InkDocument.Page.bitmap(
        PKDrawing(strokes: visible), rect: rect, scale: page.previewScale)
    }
  }

  struct InkCanvas: View {
    @ObservedObject var session: InkSession
    let mode: InkMode
    let color: NSColor
    let finger: Bool
    let revision: UUID
    let tap: (CGPoint, String?) -> Void
    let pin: (CGPoint, String?) -> Void
    @StateObject private var pointer = InkPointer()
    @GestureState private var dragging = false
    @State private var patches: [InkPatch] = []
    @State private var preview: CGImage?
    @State private var bounds: [CGRect] = []
    @State private var displayed: UUID?
    @State private var previewPage: String?
    @State private var pending: [InkDocument.Stroke] = []
    @State private var zoom = 1.0
    private var page: InkDocument.Page { session.current.page }

    var body: some View {
      GeometryReader { geo in
        let scale =
          zoom * min(geo.size.width / page.width, geo.size.height / min(page.height, 1024))
        ScrollView([.horizontal, .vertical]) {
          paper.scaleEffect(scale, anchor: .topLeading)
            .frame(width: page.width * scale, height: page.height * scale, alignment: .topLeading)
            .overlay {
              if let presence = session.together?.presence {
                InkPeerOverlay(presence: presence, page: page.id, scale: scale)
              }
            }
            .frame(minWidth: geo.size.width, minHeight: geo.size.height)
        }.id(page.id)
          .overlay(alignment: .bottomTrailing) {
            HStack {
              Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom = max(1, zoom / 1.5) }
              Button("Zoom in", systemImage: "plus.magnifyingglass") { zoom = min(4, zoom * 1.5) }
            }.labelStyle(.iconOnly).padding(6).background(.regularMaterial, in: Capsule()).padding(
              6)
          }
      }
      .onAppear {
        session.prepareCanvas = { [weak pointer = pointer] in try pointer?.requireFinished() }
      }
      .onChange(of: dragging) { _, active in
        if !active {
          pointer.clear()
          session.together?.presence.lift()
        }
      }
      .onChange(of: page.id) { _, _ in
        pointer.clear()
        patches.removeAll()
        pending.removeAll()
      }
      .task(id: revision) {
        do {
          if previewPage == page.id { try await Task.sleep(for: .milliseconds(65)) }
          let result = try await Task.detached { [page] in try page.preview() }.value
          try Task.checkCancellation()
          guard session.canvasRevision == revision else { return }
          patches.removeAll()
          displayed = revision
          previewPage = page.id
          pending.removeAll()
          preview = result.image
          bounds = result.drawing.strokes.map(\.renderBounds)
        } catch is CancellationError {} catch { session.issue = error.localizedDescription }
      }
    }

    private var paper: some View {
      ZStack(alignment: .topLeading) {
        Color.white
        if let preview, previewPage == page.id { Image(decorative: preview, scale: 1).resizable() }
        ForEach(patches) { patch in
          if patch.pageID == page.id {
            Image(decorative: patch.image, scale: 1).resizable().background(.white)
              .frame(width: patch.rect.width, height: patch.rect.height)
              .offset(x: patch.rect.minX, y: patch.rect.minY)
          }
        }
        ForEach(pending, id: \.id) { item in
          if let stroke = page.strokes.last(where: { $0.id == item.id }) {
            Path { path in
              let t = stroke.transform
              path.addLines(stroke.points.map { CGPoint(x: $0.x + t[4], y: $0.y + t[5]) })
            }.stroke(
              Color(
                .sRGB, red: stroke.rgba[0], green: stroke.rgba[1], blue: stroke.rgba[2],
                opacity: stroke.tool == .marker ? 0.45 : 1),
              style: StrokeStyle(
                lineWidth: stroke.tool == .marker ? 18 : 3, lineCap: .round, lineJoin: .round))
          }
        }
        if mode == .pen || mode == .marker {
          LiveInk(pointer: pointer, marker: mode == .marker, color: color)
        }
        ForEach(page.boxes, id: \.id) { box in
          Text(verbatim: box.text).font(.system(size: box.fontSize)).foregroundStyle(.black)
            .frame(width: box.width, height: box.height, alignment: .topLeading)
            .clipped().border(mode == .text ? .teal : .clear).offset(x: box.x, y: box.y)
        }
        if mode == .pin {
          ForEach(page.pins, id: \.id) { item in
            Image(systemName: "mappin.circle.fill").font(.title).foregroundStyle(.orange)
              .position(x: item.x, y: item.y)
          }
        }
      }.frame(width: page.width, height: page.height).clipped().contentShape(Rectangle())
        .onContinuousHover { phase in
          guard !dragging, let presence = session.together?.presence else { return }
          switch phase {
          case .active(let point):
            presence.move(point, on: page, marker: mode == .marker, contact: false)
          case .ended: presence.lift(cancelled: true)
          }
        }
        .gesture(
          DragGesture(minimumDistance: 0).updating($dragging) { _, active, _ in active = true }
            .onChanged { event in
              pointer.append(clamp(event.location))
              session.together?.presence.move(event.location, on: page, marker: mode == .marker)
            }.onEnded { event in
              defer {
                pointer.clear()
                session.together?.presence.lift()
              }
              finish(event.startLocation, clamp(event.location))
            })
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
      CGPoint(x: min(page.width, max(0, p.x)), y: min(page.height, max(0, p.y)))
    }

    private func finish(_ start: CGPoint, _ end: CGPoint) {
      let dx = end.x - start.x
      let dy = end.y - start.y
      let moved = hypot(dx, dy) > 4
      switch mode {
      case .pen, .marker:
        do {
          let stroke = try InkDocument.Stroke.pointer(
            pointer.samples, color: color, marker: mode == .marker)
          if session.edit(resetCanvas: true, { $0.page.strokes.append(stroke) }) {
            pending.append(stroke)
          }
        } catch { session.issue = error.localizedDescription }
      case .text:
        let hit = page.boxes.lastIndex {
          CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height).contains(start)
        }
        guard let i = hit, moved else {
          tap(start, hit.map { page.boxes[$0].id })
          return
        }
        var box = page.boxes[i]
        box.x = min(page.width - box.width, max(0, box.x + dx))
        box.y = min(page.height - box.height, max(0, box.y + dy))
        session.edit { $0.page.boxes[i] = box }
      case .pin:
        let hit = page.pins.lastIndex { hypot($0.x - start.x, $0.y - start.y) <= 20 }
        guard let i = hit, moved else {
          pin(start, hit.map { page.pins[$0].id })
          return
        }
        session.edit {
          $0.page.pins[i].x = end.x
          $0.page.pins[i].y = end.y
        }
      case .erase, .select:
        let cached =
          displayed == session.canvasRevision && bounds.count == page.strokes.count ? bounds : nil
        guard let i = page.hitStroke(start, cachedBounds: cached) else { return }
        guard mode == .erase || moved else { return }
        let before = page
        do {
          var after = before
          var dirty = try before.strokes[i].pencilStroke().renderBounds
          if mode == .erase {
            after.strokes.remove(at: i)
          } else {
            after.strokes[i].transform[4] += dx
            after.strokes[i].transform[5] += dy
            dirty = dirty.union(try after.strokes[i].pencilStroke().renderBounds)
          }
          var known: [String: CGRect] = [:]
          if let cached {
            for j in before.strokes.indices where j != i { known[before.strokes[j].id] = cached[j] }
          }
          let pendingIDs = Set(pending.map(\.id))
          var background = after
          background.strokes.removeAll { pendingIDs.contains($0.id) }
          let patch = try InkPatch(page: background, dirty: dirty, cached: known)
          if session.edit(resetCanvas: true, { $0.page = after }), let patch {
            patches.append(patch)
          }
        } catch { session.issue = error.localizedDescription }
      }
    }
  }
#endif
