import SwiftUI
import XCTest

@testable import Cairn

final class AppearanceTests: XCTestCase {
  /// WCAG relative luminance of a color in one appearance.
  private func luminance(_ color: EditorColor, dark: Bool) throws -> Double {
    var red: CGFloat = 0
    var green: CGFloat = 0
    var blue: CGFloat = 0
    #if os(macOS)
      let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
      appearance.performAsCurrentDrawingAppearance {
        if let rgb = color.usingColorSpace(.sRGB) {
          rgb.getRed(&red, green: &green, blue: &blue, alpha: nil)
        }
      }
    #else
      let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
      XCTAssertTrue(
        color.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: nil))
    #endif
    func linear(_ value: CGFloat) -> Double {
      let value = min(1, max(0, Double(value)))
      return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
  }

  func testAccentIsReadableAsText() throws {
    for dark in [false, true] {
      let fill = try luminance(.cairnFill, dark: dark)
      XCTAssertGreaterThan(1.05 / (fill + 0.05), 4.5)
    }
    // Grouped forms in light appearance are slightly darker than white.
    let grouped = EditorColor(red: 0.949, green: 0.949, blue: 0.969, alpha: 1)
    let light = try luminance(.cairn, dark: false)
    XCTAssertGreaterThan((try luminance(grouped, dark: false) + 0.05) / (light + 0.05), 4.5)
    let dark = try luminance(.cairn, dark: true)
    XCTAssertGreaterThan((dark + 0.05) / 0.05, 4.5)
  }

  func testUnknownThemeFollowsSystem() {
    XCTAssertEqual(Theme.scheme("Light"), .light)
    XCTAssertEqual(Theme.scheme("Dark"), .dark)
    XCTAssertNil(Theme.scheme("System"))
    XCTAssertNil(Theme.scheme(""))
  }
}
