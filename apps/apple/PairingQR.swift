import CoreImage
import CoreImage.CIFilterBuiltins
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import Vision

#if os(iOS)
  import AVFoundation
  import VisionKit
#endif

enum PairingQRFault: LocalizedError {
  case invalidCode, unreadable, missing, foreign, tooLarge

  var errorDescription: String? {
    switch self {
    case .invalidCode: "This is not a valid pairing or invitation code."
    case .unreadable: "The image could not be read."
    case .missing: "No QR code was found in the image."
    case .foreign: "This QR code is not a Cairn pairing code."
    case .tooLarge: "The image is too large. Use a screenshot or photo under 50 MB."
    }
  }
}

/// A pairing QR code carries the same code the text field accepts, behind a
/// `cairn-pair:` prefix. The prefix keeps generic scanners from treating the
/// credentials as a web search. Everything happens in memory on this device.
enum PairingQRCode {
  static let prefix = "cairn-pair:"
  static let imageLimit = 50 << 20

  /// The text to encode. Throws unless the code is a valid pairing code.
  static func payload(_ code: String) throws -> String {
    let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (try? SyncPair(code: code)) != nil else { throw PairingQRFault.invalidCode }
    return prefix + code
  }

  /// The pairing code in scanned text. Accepts the prefixed and the bare form.
  static func code(payload: String) throws -> String {
    var code = payload.trimmingCharacters(in: .whitespacesAndNewlines)
    if code.lowercased().hasPrefix(prefix) { code.removeFirst(prefix.count) }
    guard (try? SyncPair(code: code)) != nil else { throw PairingQRFault.foreign }
    return code
  }

  /// Renders the code with a four-module quiet zone. `scale` is pixels per module.
  static func image(_ code: String, scale: Int = 8) throws -> CGImage {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(try payload(code).utf8)
    filter.correctionLevel = "M"
    guard let symbol = filter.outputImage else { throw PairingQRFault.invalidCode }
    let frame = symbol.extent.insetBy(dx: -3, dy: -3)
    let size = CGFloat(max(scale, 1))
    let padded = symbol.composited(over: CIImage(color: .white).cropped(to: frame))
      .transformed(by: CGAffineTransform(scaleX: size, y: size))
    guard
      let image = CIContext(options: [.cacheIntermediates: false])
        .createCGImage(padded, from: padded.extent)
    else { throw PairingQRFault.invalidCode }
    return image
  }

  /// Finds a pairing code in an encoded image such as a screenshot or photo.
  static func code(image data: Data) throws -> String {
    guard data.count <= imageLimit else { throw PairingQRFault.tooLarge }
    guard let input = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
      throw PairingQRFault.unreadable
    }
    return try scan(input)
  }

  static func code(image: CGImage) throws -> String {
    try scan(CIImage(cgImage: image))
  }

  private static func scan(_ image: CIImage) throws -> String {
    let request = VNDetectBarcodesRequest()
    request.symbologies = [.qr]
    let found: [String]
    do {
      try VNImageRequestHandler(ciImage: image).perform([request])
      found = (request.results ?? []).compactMap(\.payloadStringValue)
    } catch {
      // Vision can lack a supported compute device on the iOS simulator.
      let context = CIContext(options: [.useSoftwareRenderer: true])
      guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else { throw PairingQRFault.unreadable }
      found = detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }
    guard !found.isEmpty else { throw PairingQRFault.missing }
    for payload in found {
      if let code = try? code(payload: payload) { return code }
    }
    throw PairingQRFault.foreign
  }
}

/// Shows a pairing or invitation code as a QR code for a nearby device.
struct PairingQR: View {
  let code: String

  var body: some View {
    if let image = try? PairingQRCode.image(code) {
      VStack(spacing: 8) {
        Image(decorative: image, scale: 1)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
          .frame(maxWidth: 260, maxHeight: 260)
          .clipShape(RoundedRectangle(cornerRadius: 6))
          .accessibilityElement()
          .accessibilityLabel("Pairing QR code")
          .accessibilityHint("Scan with Cairn on the other device.")
        Text(
          "Scan with Cairn on the other device. Anyone who photographs this code gains the same access."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      }
      .frame(maxWidth: .infinity)
      .privacySensitive()
    } else {
      Text(PairingQRFault.invalidCode.localizedDescription).foregroundStyle(.red)
    }
  }
}

/// Fills an existing code field from a QR code in a file, a photo or the camera.
struct PairingQRImport: View {
  @Binding var code: String
  @State private var choosingFile = false
  @State private var photo: PhotosPickerItem?
  @State private var busy = false
  @State private var error: String?
  #if os(iOS)
    @State private var scanning = false
  #endif

  var body: some View {
    Group {
      #if os(iOS)
        if PairingScanner.offered {
          Button {
            Task {
              if await AVCaptureDevice.requestAccess(for: .video) {
                error = nil
                scanning = true
              } else {
                error = "Allow camera access for Cairn in Settings, or import an image."
              }
            }
          } label: {
            Label("Scan QR code", systemImage: "qrcode.viewfinder")
          }
          .sheet(isPresented: $scanning) {
            PairingScannerSheet { found in
              code = found
              error = nil
            }
          }
        }
      #endif
      Button {
        choosingFile = true
      } label: {
        Label("Import QR code from file…", systemImage: "doc.viewfinder")
      }
      .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.image]) { result in
        guard case .success(let url) = result else { return }
        load {
          let scoped = url.startAccessingSecurityScopedResource()
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
          guard size <= PairingQRCode.imageLimit else { throw PairingQRFault.tooLarge }
          return try Data(contentsOf: url)
        }
      }
      PhotosPicker(selection: $photo, matching: .images) {
        Label("Import QR code from Photos…", systemImage: "photo")
      }
      .onChange(of: photo) { _, item in
        guard let item else { return }
        photo = nil
        load {
          guard let data = try await item.loadTransferable(type: Data.self) else {
            throw PairingQRFault.unreadable
          }
          return data
        }
      }
      if busy { ProgressView() }
      if let error { Text(error).font(.caption).foregroundStyle(.red) }
    }
    .disabled(busy)
  }

  private func load(_ read: @escaping @Sendable () async throws -> Data) {
    busy = true
    error = nil
    Task {
      do {
        code = try await Task.detached { try PairingQRCode.code(image: try await read()) }.value
      } catch {
        self.error = (error as? PairingQRFault)?.localizedDescription
          ?? PairingQRFault.unreadable.localizedDescription
      }
      busy = false
    }
  }
}

#if os(iOS)
  private struct PairingScannerSheet: View {
    let found: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var message = "Point the camera at a Cairn pairing QR code."

    var body: some View {
      NavigationStack {
        PairingScanner { payload in
          do {
            found(try PairingQRCode.code(payload: payload))
            dismiss()
          } catch {
            message = error.localizedDescription
          }
        }
        .ignoresSafeArea(edges: .bottom)
        .safeAreaInset(edge: .bottom) {
          Text(message)
            .font(.callout)
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
        }
        .navigationTitle("Scan QR code")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
      }
    }
  }

  private struct PairingScanner: UIViewControllerRepresentable {
    let scanned: (String) -> Void

    /// Requesting the camera without a usage description terminates the app.
    @MainActor static var offered: Bool {
      DataScannerViewController.isSupported
        && Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil
    }

    func makeCoordinator() -> Coordinator { Coordinator(scanned: scanned) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
      let scanner = DataScannerViewController(
        recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
      scanner.delegate = context.coordinator
      try? scanner.startScanning()
      return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
      context.coordinator.scanned = scanned
    }

    static func dismantleUIViewController(
      _ scanner: DataScannerViewController, coordinator: Coordinator
    ) {
      scanner.stopScanning()
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
      var scanned: (String) -> Void

      init(scanned: @escaping (String) -> Void) { self.scanned = scanned }

      func dataScanner(
        _ scanner: DataScannerViewController, didAdd items: [RecognizedItem],
        allItems: [RecognizedItem]
      ) {
        for case .barcode(let barcode) in items {
          if let payload = barcode.payloadStringValue { scanned(payload) }
        }
      }
    }
  }
#endif
