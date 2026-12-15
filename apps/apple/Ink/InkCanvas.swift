import PencilKit
import SwiftUI

enum InkMode: String, CaseIterable {
  case pen = "Pen"
  case marker = "Marker"
  case erase = "Erase"
  case select = "Select"
  case text = "Text"
  case pin = "Pin"
  var symbol: String {
    switch self {
    case .pen: "pencil.tip"
    case .marker: "highlighter"
    case .erase: "eraser"
    case .select: "lasso"
    case .text: "textformat"
    case .pin: "mappin.and.ellipse"
    }
  }
  var draws: Bool { self != .text && self != .pin }
}

#if os(iOS)
  // Match the earlier path, independent of layer order. A pasted duplicate or a
  // split with no remaining match gets a fresh ID. Untouched samples stay verbatim.
  extension InkDocument.Stroke {
    private struct Key: Hashable {
      let date: Date
      let seed: UInt32
      init(_ stroke: PKStroke) {
        date = stroke.path.creationDate
        seed = stroke.randomSeed
      }
    }

    static func reconcile(_ drawing: PKDrawing, previous: PKDrawing, records: [Self]) throws
      -> [Self]
    {
      let old = previous.strokes
      guard old.count == records.count else { throw InkError.invalid }
      let next = drawing.strokes
      var available = Dictionary(grouping: old.indices, by: { Key(old[$0]) })
      let unique = Set(available.compactMap { $0.value.count == 1 ? $0.key : nil })
      let counts = Dictionary(grouping: next.indices, by: { Key(next[$0]) })
      var matches = [Int?](repeating: nil, count: next.count)
      // Reserve unchanged copies first. A moved duplicate must not steal the
      // ID of an untouched sibling later in layer order.
      for pass in 0...2 {
        for j in next.indices where matches[j] == nil {
          let stroke = next[j]
          let key = Key(stroke)
          guard let candidates = available[key],
            let position = candidates.firstIndex(where: { i in
              if pass == 2 || (unique.contains(key) && counts[key]?.count == 1) { return true }
              let prior = old[i]
              let identical = (stroke.path as AnyObject) === (prior.path as AnyObject)
              if pass == 1 { return identical }
              guard prior.transform == stroke.transform, prior.mask == stroke.mask else {
                return false
              }
              if identical { return true }
              return (try? Self(stroke, id: records[i].id)) == records[i]
            })
          else { continue }
          matches[j] = available[key]?.remove(at: position)
        }
      }
      return try next.enumerated().map { j, stroke in
        guard let i = matches[j] else {
          return try Self(stroke, id: UUID().uuidString)
        }
        let prior = old[i]
        if (stroke.path as AnyObject) === (prior.path as AnyObject),
          stroke.transform == prior.transform, stroke.ink.inkType == prior.ink.inkType,
          stroke.ink.color == prior.ink.color, stroke.mask == prior.mask
        {
          return records[i]
        }
        let fresh = try Self(stroke, id: records[i].id)
        return fresh == records[i] ? records[i] : fresh
      }
    }
  }

  struct InkCanvas: UIViewRepresentable {
    let session: InkSession
    let mode: InkMode
    let color: UIColor
    let finger: Bool
    let revision: UUID
    let tap: (CGPoint, String?) -> Void
    let pin: (CGPoint, String?) -> Void

    func makeUIView(context: Context) -> Surface { Surface(frame: .zero) }
    func updateUIView(_ view: Surface, context: Context) { view.update(self) }

    final class Surface: UIView, PKCanvasViewDelegate, UIGestureRecognizerDelegate {
      let canvas = PKCanvasView()
      private let overlay = UIView()
      private var cursors: (UIView & UIContentView)?
      private var cursorPage: String?
      private var cursorScale: CGFloat = 0
      private var cursorOffset = CGPoint.zero
      private var configuration: InkCanvas?
      private var installing = false
      private func install(_ drawing: PKDrawing) {
        installing = true
        defer { installing = false }
        canvas.drawing = drawing
        previous = canvas.drawing
      }
      private var previous = PKDrawing()
      private var installed: UUID?
      private var pageID: String?
      private var pageHeight: CGFloat?
      private var moving: String?
      private var origin = CGPoint.zero
      private lazy var move = UIPanGestureRecognizer(target: self, action: #selector(dragged))
      private lazy var touch = UITapGestureRecognizer(target: self, action: #selector(tapped))
      private lazy var hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
      override var undoManager: UndoManager? { nil }

      override init(frame: CGRect) {
        super.init(frame: frame)
        overrideUserInterfaceStyle = .light
        canvas.maximumSupportedContentVersion = .version1
        canvas.backgroundColor = .white
        canvas.isOpaque = true
        canvas.bounces = false
        canvas.bouncesZoom = false
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.delegate = self
        canvas.drawingGestureRecognizer.addTarget(self, action: #selector(previewGesture))
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        hover.cancelsTouchesInView = false
        canvas.addGestureRecognizer(hover)
        addSubview(canvas)
        overlay.isUserInteractionEnabled = false
        overlay.clipsToBounds = true
        addSubview(overlay)
        move.maximumNumberOfTouches = 1
        move.delegate = self
        hold.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        touch.require(toFail: hold)
        for g in [move, touch, hold] { addGestureRecognizer(g) }
        canvas.panGestureRecognizer.require(toFail: move)
      }
      required init?(coder: NSCoder) { nil }

      override func layoutSubviews() {
        super.layoutSubviews()
        guard let page = configuration?.session.current.page, bounds.width > 0, bounds.height > 0
        else { return }
        let fit = min(bounds.width / page.width, bounds.height / min(page.height, 1024))
        let size = CGSize(width: page.width * fit, height: min(bounds.height, page.height * fit))
        let rect = CGRect(
          x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width,
          height: size.height)
        if pageID != page.id || canvas.frame != rect || pageHeight != page.height {
          let samePage = pageID == page.id
          let oldZoom = canvas.zoomScale
          let center = CGPoint(
            x: (canvas.contentOffset.x + canvas.bounds.width / 2) / oldZoom,
            y: (canvas.contentOffset.y + canvas.bounds.height / 2) / oldZoom)
          pageID = page.id
          pageHeight = page.height
          canvas.frame = rect
          overlay.frame = rect
          canvas.maximumZoomScale = max(6, fit * 4)
          canvas.minimumZoomScale = min(1, fit)
          canvas.zoomScale = 1
          canvas.contentSize = page.bounds.size
          canvas.minimumZoomScale = fit
          let zoom = samePage ? min(canvas.maximumZoomScale, max(fit, oldZoom)) : fit
          canvas.zoomScale = zoom
          canvas.contentOffset =
            samePage
            ? CGPoint(
              x: max(0, min(page.width * zoom - rect.width, center.x * zoom - rect.width / 2)),
              y: max(0, min(page.height * zoom - rect.height, center.y * zoom - rect.height / 2)))
            : .zero
        }
        positionLabels()
      }

      func update(_ value: InkCanvas) {
        let prior = configuration
        configuration = value
        isUserInteractionEnabled = !value.session.saving && !value.session.closingTogether
        value.session.prepareCanvas = { [weak self] in
          guard let self else { return }
          switch self.canvas.drawingGestureRecognizer.state {
          case .began, .changed: throw VaultIssue("Finish the current stroke before saving.")
          default: break
          }
          try self.capture()
          self.isUserInteractionEnabled = false
        }
        value.session.resumeCanvas = { [weak self] in self?.isUserInteractionEnabled = true }
        let page = value.session.current.page
        if installed != value.revision {
          do {
            let next = PKDrawing(strokes: try page.strokes.map { try $0.pencilStroke() })
            installed = value.revision
            install(next)
            setNeedsLayout()
          } catch {
            DispatchQueue.main.async {
              value.session.issue = "Cannot load the strokes on this page."
            }
            return
          }
        }
        if prior?.mode != value.mode || prior?.color != value.color || prior?.finger != value.finger
        {
          canvas.drawingPolicy = value.finger ? .anyInput : .pencilOnly
          switch value.mode {
          case .pen: canvas.tool = PKInkingTool(.pen, color: value.color, width: 3)
          case .marker: canvas.tool = PKInkingTool(.marker, color: value.color, width: 18)
          case .erase: canvas.tool = PKEraserTool(.bitmap)
          case .select: canvas.tool = PKLassoTool()
          case .text, .pin: break
          }
          if #available(iOS 18, *) {
            canvas.isDrawingEnabled = value.mode.draws
          } else {
            canvas.drawingGestureRecognizer.isEnabled = value.mode.draws
          }
          touch.isEnabled = !value.mode.draws
          move.isEnabled = !value.mode.draws
          hold.isEnabled =
            value.session.together == nil && !value.finger
            && (value.mode == .pen || value.mode == .marker)
        }
        for view in overlay.subviews { view.removeFromSuperview() }
        for box in page.boxes {
          let label = UILabel()
          label.text = box.text
          label.textColor = .black
          label.numberOfLines = 0
          label.accessibilityIdentifier = box.id
          label.layer.borderColor = UIColor.systemTeal.cgColor
          label.layer.borderWidth = value.mode == .text ? 1 : 0
          overlay.addSubview(label)
        }
        if value.mode == .pin {
          for pin in page.pins {
            let icon = UIImageView(image: UIImage(systemName: "mappin.circle.fill"))
            icon.tintColor = .systemOrange
            icon.accessibilityIdentifier = pin.id
            overlay.addSubview(icon)
          }
        }
        positionLabels()
      }

      private func positionLabels() {
        guard let page = configuration?.session.current.page else { return }
        let z = canvas.zoomScale
        let offset = canvas.contentOffset
        if let presence = configuration?.session.together?.presence {
          if cursorPage != page.id || cursorScale != z || cursorOffset != offset {
            cursorPage = page.id
            cursorScale = z
            cursorOffset = offset
            let id = page.id
            let content = UIHostingConfiguration {
              InkPeerOverlay(presence: presence, page: id, scale: z, offset: offset)
            }.margins(.all, 0)
            if let cursors {
              cursors.configuration = content
            } else {
              let view = content.makeContentView()
              view.isUserInteractionEnabled = false
              addSubview(view)
              cursors = view
            }
          }
          cursors?.frame = overlay.frame
        }
        for (i, view) in overlay.subviews.enumerated() {
          if let label = view as? UILabel, page.boxes.indices.contains(i) {
            let box = page.boxes[i]
            label.font = .systemFont(ofSize: max(0.1, box.fontSize * z))
            let width = box.width * z
            let height = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
              .height
            label.frame = CGRect(
              x: box.x * z - offset.x, y: box.y * z - offset.y, width: width,
              height: min(height, box.height * z))
          } else if page.pins.indices.contains(i - page.boxes.count) {
            let p = page.pins[i - page.boxes.count]
            view.frame = CGRect(
              x: p.x * z - offset.x - 15, y: p.y * z - offset.y - 15, width: 30, height: 30)
          }
        }
      }
      func scrollViewDidZoom(_ scrollView: UIScrollView) { positionLabels() }
      func scrollViewDidScroll(_ scrollView: UIScrollView) { positionLabels() }

      @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        guard let config = configuration, let presence = config.session.together?.presence,
          !presence.local.drawing
        else { return }
        if gesture.state == .began || gesture.state == .changed, let p = point(gesture) {
          presence.move(
            p, on: config.session.current.page, marker: config.mode == .marker, contact: false)
        } else {
          presence.lift(cancelled: true)
        }
      }

      @objc private func previewGesture(_ gesture: UIGestureRecognizer) {
        guard let session = configuration?.session else { return }
        switch gesture.state {
        case .began, .changed:
          session.beginPreviewGesture()
          if let presence = session.together?.presence, let p = point(gesture) {
            presence.move(p, on: session.current.page, marker: configuration?.mode == .marker)
          }
        case .ended:
          session.together?.presence.lift()
          if session.together != nil { captureOrRestore() }
          session.settlePreviewGesture()
        case .cancelled, .failed:
          session.together?.presence.lift(cancelled: true)
          if session.together != nil && canvas.drawing != previous { install(previous) }
          session.finishPreviewGesture(cancelled: true)
        default: break
        }
      }

      func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        let state = canvasView.drawingGestureRecognizer.state
        if state == .began || state == .changed {
          configuration?.session.beginPreviewGesture()
          // A collaborative addition is immutable once recorded. Wait for the
          // whole path rather than treating intermediate samples as edits.
          if configuration?.session.together != nil { return }
        }
        captureOrRestore()
      }

      private func captureOrRestore() {
        guard !installing, configuration?.session.saving == false else { return }
        do { try capture() } catch {
          install(previous)
          configuration?.session.issue = error.localizedDescription
        }
      }

      private func capture() throws {
        guard let config = configuration, installed == config.session.canvasRevision,
          canvas.drawing != previous
        else { return }
        let drawing = canvas.drawing
        let strokes = try InkDocument.Stroke.reconcile(
          drawing, previous: previous, records: config.session.current.page.strokes)
        if strokes == config.session.current.page.strokes {
          previous = drawing
          return
        }
        guard config.session.edit({ $0.page.strokes = strokes }) else {
          install(previous)
          throw VaultIssue(config.session.issue ?? "The stroke could not be recorded.")
        }
        previous = drawing
      }

      private func point(_ sender: UIGestureRecognizer) -> CGPoint? {
        let p = sender.location(in: overlay)
        guard overlay.bounds.contains(p) else { return nil }
        return CGPoint(
          x: (p.x + canvas.contentOffset.x) / canvas.zoomScale,
          y: (p.y + canvas.contentOffset.y) / canvas.zoomScale)
      }
      private func item(_ sender: UIGestureRecognizer) -> UIView? {
        let p = sender.location(in: overlay)
        return overlay.subviews.reversed().first {
          ($0 is UILabel) == (configuration?.mode == .text)
            && $0.frame.insetBy(dx: -5, dy: -5).contains(p)
        }
      }
      override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer !== move || item(move) != nil
      }
      @objc private func tapped() {
        guard let p = point(touch), let config = configuration else { return }
        let id = item(touch)?.accessibilityIdentifier
        if config.mode == .text { config.tap(p, id) } else { config.pin(p, id) }
      }
      @objc private func held() {
        if hold.state == .began, let p = point(hold) { configuration?.pin(p, nil) }
      }
      @objc private func dragged() {
        guard let config = configuration else { return }
        if move.state == .began, let view = item(move) {
          moving = view.accessibilityIdentifier
          origin = view.center
        }
        guard let id = moving,
          let view = overlay.subviews.first(where: { $0.accessibilityIdentifier == id })
        else { return }
        let delta = move.translation(in: overlay)
        view.center = CGPoint(x: origin.x + delta.x, y: origin.y + delta.y)
        if move.state == .ended {
          let dx = delta.x / canvas.zoomScale
          let dy = delta.y / canvas.zoomScale
          config.session.edit { state in
            var page = state.page
            if let i = page.boxes.firstIndex(where: { $0.id == id }) {
              var box = page.boxes[i]
              box.x = min(page.width - box.width, max(0, box.x + dx))
              box.y = min(page.height - box.height, max(0, box.y + dy))
              page.boxes[i] = box
            } else if let i = page.pins.firstIndex(where: { $0.id == id }) {
              page.pins[i].x = min(page.width, max(0, page.pins[i].x + dx))
              page.pins[i].y = min(page.height, max(0, page.pins[i].y + dy))
            }
            state.page = page
          }
          moving = nil
        } else if move.state == .cancelled {
          moving = nil
          positionLabels()
        }
      }
    }
  }
#endif
