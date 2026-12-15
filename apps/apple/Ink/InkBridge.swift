import PencilKit

#if os(macOS)
  import AppKit
  typealias InkColor = NSColor
  typealias InkPath = NSBezierPath
#else
  import UIKit
  typealias InkColor = UIColor
  typealias InkPath = UIBezierPath
#endif

extension InkDocument.Command {
  static func capture(_ path: CGPath) throws -> [Self] {
    var commands = [Self]()
    var supported = true
    path.applyWithBlock { element in
      let p = element.pointee.points
      switch element.pointee.type {
      case .moveToPoint: commands.append(.move(p[0].x, p[0].y))
      case .addLineToPoint: commands.append(.line(p[0].x, p[0].y))
      case .addQuadCurveToPoint: commands.append(.quad(p[0].x, p[0].y, p[1].x, p[1].y))
      case .addCurveToPoint: commands.append(.cubic(p[0].x, p[0].y, p[1].x, p[1].y, p[2].x, p[2].y))
      case .closeSubpath: commands.append(.close)
      @unknown default: supported = false
      }
    }
    guard supported else { throw InkError.unsupported }
    return commands
  }

  static func path(_ commands: [Self]) -> InkPath {
    let path = CGMutablePath()
    for command in commands {
      switch command {
      case .move(let x, let y): path.move(to: CGPoint(x: x, y: y))
      case .line(let x, let y): path.addLine(to: CGPoint(x: x, y: y))
      case .quad(let a, let b, let x, let y):
        path.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: a, y: b))
      case .cubic(let a, let b, let c, let d, let x, let y):
        path.addCurve(
          to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
      case .close: path.closeSubpath()
      }
    }
    return InkPath(cgPath: path)
  }
}

extension InkDocument.Stroke {
  // IDs belong to the document. PencilKit on iOS 17 cannot supply them.
  init(_ stroke: PKStroke, id: String) throws {
    let tool: Tool
    switch stroke.ink.inkType {
    case .pen: tool = .pen
    case .marker: tool = .marker
    default: throw InkError.unsupported
    }
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let rgba = stroke.ink.color.cgColor.converted(
        to: space, intent: .defaultIntent, options: nil)?.components
    else { throw InkError.unsupported }
    let t = stroke.transform
    self.init(
      id: id, tool: tool, rgba: rgba.map(Double.init), seed: stroke.randomSeed,
      created: stroke.path.creationDate.timeIntervalSince1970,
      transform: [t.a, t.b, t.c, t.d, t.tx, t.ty],
      mask: try stroke.mask.map { try InkDocument.Command.capture($0.cgPath) },
      points: stroke.path.map { p in
        .init(
          x: p.location.x, y: p.location.y, time: p.timeOffset, width: p.size.width,
          height: p.size.height,
          opacity: p.opacity, force: p.force, azimuth: p.azimuth, altitude: p.altitude,
          secondaryScale: p.secondaryScale)
      })
  }

  func pencilStroke() throws -> PKStroke {
    guard transform.count == 6, rgba.count == 4, !points.isEmpty,
      let space = CGColorSpace(name: CGColorSpace.sRGB),
      let color = CGColor(colorSpace: space, components: rgba.map { CGFloat($0) })
    else { throw InkError.invalid }
    #if os(macOS)
      guard let inkColor = InkColor(cgColor: color) else { throw InkError.invalid }
    #else
      let inkColor = InkColor(cgColor: color)
    #endif
    let path = PKStrokePath(
      controlPoints: points.map { p in
        PKStrokePoint(
          location: CGPoint(x: p.x, y: p.y), timeOffset: p.time,
          size: CGSize(width: p.width, height: p.height), opacity: p.opacity, force: p.force,
          azimuth: p.azimuth, altitude: p.altitude, secondaryScale: p.secondaryScale)
      }, creationDate: Date(timeIntervalSince1970: created))
    let t = transform
    return PKStroke(
      ink: PKInk(tool == .pen ? .pen : .marker, color: inkColor), path: path,
      transform: CGAffineTransform(a: t[0], b: t[1], c: t[2], d: t[3], tx: t[4], ty: t[5]),
      mask: mask.map(InkDocument.Command.path), randomSeed: seed)
  }
}
