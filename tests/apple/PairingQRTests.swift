import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import Cairn

final class PairingQRTests: XCTestCase {
  private func code(invitation: Bool = false, server: String = "https://sync.example.com") throws
    -> String
  {
    let pair = SyncPair(
      server: try XCTUnwrap(URL(string: server)), share: String(repeating: "a", count: 32),
      token: String(repeating: "b", count: 64), key: Data(repeating: 7, count: 32),
      folderOnly: invitation ? true : nil,
      memberID: invitation ? String(repeating: "c", count: 32) : nil,
      invitation: invitation ? true : nil)
    return try JSONEncoder().encode(pair).base64EncodedString()
  }

  private func png(_ image: CGImage) throws -> Data {
    let data = NSMutableData()
    let out = try XCTUnwrap(
      CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(out, image, nil)
    XCTAssertTrue(CGImageDestinationFinalize(out))
    return data as Data
  }

  func testPayloadRoundTrip() throws {
    let code = try code()
    let payload = try PairingQRCode.payload("  \(code)\n")
    XCTAssertEqual(payload, "cairn-pair:" + code)
    XCTAssertEqual(try PairingQRCode.code(payload: payload), code)
    XCTAssertEqual(try PairingQRCode.code(payload: "CAIRN-PAIR:" + code + "\n"), code)
    XCTAssertEqual(try PairingQRCode.code(payload: code), code)
  }

  func testRejectsInvalidCodes() throws {
    let insecure = try code(server: "http://sync.example.com")
    for bad in ["", "hello", "https://example.com", "cairn-pair:", insecure] {
      XCTAssertThrowsError(try PairingQRCode.payload(bad))
      XCTAssertThrowsError(try PairingQRCode.image(bad))
      XCTAssertThrowsError(try PairingQRCode.code(payload: bad))
      XCTAssertThrowsError(try PairingQRCode.code(payload: "cairn-pair:" + bad))
    }
  }

  func testImageRoundTrip() throws {
    for code in [try code(), try code(invitation: true)] {
      let image = try PairingQRCode.image(code)
      XCTAssertEqual(image.width, image.height)
      XCTAssertEqual(try PairingQRCode.code(image: image), code)
      let scanned = try PairingQRCode.code(image: try png(image))
      XCTAssertEqual(scanned, code)
      XCTAssertEqual(try SyncPair(code: scanned), try SyncPair(code: code))
    }
  }

  func testRejectsOtherImages() throws {
    XCTAssertThrowsError(try PairingQRCode.code(image: Data("not an image".utf8))) {
      XCTAssertEqual($0 as? PairingQRFault, .unreadable)
    }
    let space = CGColorSpaceCreateDeviceRGB()
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    XCTAssertThrowsError(try PairingQRCode.code(image: try XCTUnwrap(context.makeImage()))) {
      XCTAssertEqual($0 as? PairingQRFault, .missing)
    }
    XCTAssertThrowsError(
      try PairingQRCode.code(image: Data(count: PairingQRCode.imageLimit + 1))
    ) { XCTAssertEqual($0 as? PairingQRFault, .tooLarge) }
  }
}
