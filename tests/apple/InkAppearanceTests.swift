import PencilKit
import XCTest

@testable import Cairn

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

/// #122: off-screen ink renders must not follow the system's Dark Mode, because
/// pages are always drawn on white paper.
final class InkAppearanceTests: XCTestCase {
  private let rect = CGRect(x: 0, y: 0, width: 120, height: 120)

  private func blackStroke() -> PKDrawing {
    #if os(macOS)
      let black = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    #else
      let black = UIColor(red: 0, green: 0, blue: 0, alpha: 1)
    #endif
    let points = stride(from: 10.0, through: 110.0, by: 2).map { x in
      PKStrokePoint(
        location: CGPoint(x: x, y: 60), timeOffset: x / 100, size: CGSize(width: 12, height: 12),
        opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
    }
    let path = PKStrokePath(controlPoints: points, creationDate: Date())
    return PKDrawing(strokes: [PKStroke(ink: PKInk(.pen, color: black), path: path)])
  }

  /// Darkest luminance (0...255) after compositing the ink over white paper.
  private func darkest(_ image: CGImage) throws -> Int {
    let width = image.width
    let height = image.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
      else { return false }
      let frame = CGRect(x: 0, y: 0, width: width, height: height)
      context.setFillColor(gray: 1, alpha: 1)
      context.fill(frame)
      context.draw(image, in: frame)
      return true
    }
    XCTAssertTrue(drawn)
    var low = 255
    for i in stride(from: 0, to: pixels.count, by: 4) {
      let luminance = (Int(pixels[i]) * 299 + Int(pixels[i + 1]) * 587 + Int(pixels[i + 2]) * 114) / 1000
      low = min(low, luminance)
    }
    return low
  }

  private func rawRender(_ drawing: PKDrawing) throws -> CGImage {
    let raster = drawing.image(from: rect, scale: 2)
    #if os(macOS)
      return try XCTUnwrap(raster.cgImage(forProposedRect: nil, context: nil, hints: nil))
    #else
      return try XCTUnwrap(raster.cgImage)
    #endif
  }

  private func under<T>(dark: Bool, _ work: () throws -> T) throws -> T {
    #if os(macOS)
      var result: Result<T, Error>?
      if let dark = NSAppearance(named: dark ? .darkAqua : .aqua) {
        dark.performAsCurrentDrawingAppearance { result = Result { try work() } }
      }
      return try XCTUnwrap(result).get()
    #else
      var result: Result<T, Error>?
      UITraitCollection(userInterfaceStyle: dark ? .dark : .light).performAsCurrent {
        result = Result { try work() }
      }
      return try XCTUnwrap(result).get()
    #endif
  }

  /// Evidence for #122: what PencilKit itself does with a dark current appearance.
  /// This records the platform behaviour; the assertion below covers Cairn's helper.
  func testPencilKitAdaptsInkToCurrentAppearance() throws {
    let drawing = blackStroke()
    let light = try under(dark: false) { try darkest(rawRender(drawing)) }
    let dark = try under(dark: true) { try darkest(rawRender(drawing)) }
    print("InkAppearance raw black stroke · light current: \(light) · dark current: \(dark)")
    XCTAssertGreaterThan(dark, 192, "PencilKit no longer adapts ink; #122's pinning may be redundant")
    XCTAssertLessThan(light, 64, "A black stroke should render dark in a light appearance")
  }

  func testWorkerRenderDefault() async throws {
    let drawing = blackStroke()
    let luminance = try await Task.detached { [self] in try darkest(rawRender(drawing)) }.value
    print("InkAppearance raw black stroke on a detached task: \(luminance)")
  }

  /// Evidence for #122: renders with no explicit appearance while the whole app
  /// is dark, on the main actor and on a detached task, as the reader does.
  @MainActor func testAppWideDarkAppearanceProbe() async throws {
    let drawing = blackStroke()
    #if os(macOS)
      let previous = NSApp.appearance
      NSApp.appearance = NSAppearance(named: .darkAqua)
      defer { NSApp.appearance = previous }
    #else
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
      window.overrideUserInterfaceStyle = .dark
      window.makeKeyAndVisible()
      defer { window.isHidden = true }
    #endif
    let main = try darkest(rawRender(drawing))
    let worker = try await Task.detached { [self] in try darkest(rawRender(drawing)) }.value
    let fixed = try await Task.detached {
      try self.darkest(InkDocument.Page.bitmap(drawing, rect: self.rect, scale: 2))
    }.value
    print("InkAppearance app-wide dark · main raw: \(main) · detached raw: \(worker) · helper: \(fixed)")
    XCTAssertLessThan(fixed, 64)
  }

  func testOffscreenRenderStaysLightUnderDarkAppearance() async throws {
    let drawing = blackStroke()
    let main = try under(dark: true) {
      try darkest(InkDocument.Page.bitmap(drawing, rect: rect, scale: 2))
    }
    XCTAssertLessThan(main, 64, "Black ink must stay black on the page in Dark Mode")
    let worker = try await Task.detached { [self] in
      try under(dark: true) { try darkest(InkDocument.Page.bitmap(drawing, rect: rect, scale: 2)) }
    }.value
    XCTAssertLessThan(worker, 64, "Black ink must stay black when rendered off the main thread")
  }
}

#if os(macOS)
  final class InkHitTests: XCTestCase {
    func testMaskedMarkerHitsOnlyVisibleLobes() throws {
      var page = try InkExperiment.document(InkExperiment.drawing()).pages[0]
      page.strokes = [page.strokes[1]]
      for offset in [0.0, 100.0] {
        page.strokes[0].transform[4] = offset
        let bounds = try page.strokes[0].pencilStroke().renderBounds
        for cache in [nil, [bounds]] {
          XCTAssertEqual(page.hitStroke(CGPoint(x: 60 + offset, y: 100), cachedBounds: cache), 0)
          XCTAssertNil(page.hitStroke(CGPoint(x: 145 + offset, y: 100), cachedBounds: cache))
          XCTAssertEqual(page.hitStroke(CGPoint(x: 220 + offset, y: 100), cachedBounds: cache), 0)
        }
      }
    }
  }
#endif
