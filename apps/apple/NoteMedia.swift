import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension VaultDisk {
  func addMedia(_ data: Data, beside path: String, audio: Bool) throws -> String {
    guard !data.isEmpty, data.count <= InkDocument.byteLimit else {
      throw VaultIssue("Attachments must contain data and fit within 16 MiB.")
    }
    let name = (audio ? "Recording-" : "Photo-") + UUID().uuidString + (audio ? ".m4a" : ".jpg")
    let relative = ((path as NSString).deletingLastPathComponent as NSString)
      .appendingPathComponent(name)
    try installNew(relative, data: data)
    return relative
  }
}

extension InkDocument.Box {
  func media(in index: VaultIndex, from path: String) -> String? {
    guard markdown == true, text.hasPrefix("![["), text.hasSuffix("]]"),
      !text.dropFirst(3).dropLast(2).contains("]"),
      let link = noteLinks(source: text).first, link.embed,
      let target = index.target(link, from: path),
      VaultIndex.isImage(target) || VaultIndex.isAudio(target)
    else { return nil }
    return target
  }
}

enum NotePhoto {
  static func thumbnail(_ bytes: Data) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(
      source, 0,
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 2048,
      ] as CFDictionary)
  }

  static func prepare(_ data: Data) throws -> (Data, CGSize) {
    let bytes = NSMutableData()
    guard let image = thumbnail(data),
      let output = CGImageDestinationCreateWithData(
        bytes, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw VaultIssue("Couldn’t open this photo.") }
    CGImageDestinationAddImage(
      output, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
    guard CGImageDestinationFinalize(output) else {
      throw VaultIssue("Couldn’t convert this photo.")
    }
    let ratio = 320 / CGFloat(max(image.width, image.height))
    return (
      bytes as Data,
      CGSize(width: CGFloat(image.width) * ratio, height: CGFloat(image.height) * ratio)
    )
  }
}

@MainActor final class NoteRecorder: ObservableObject {
  @Published private(set) var active = false
  @Published private(set) var started: Date?
  @Published var issue: String?
  var canRetry: Bool { temporary != nil && recorder == nil }
  private var recorder: AVAudioRecorder?
  private var temporary: URL?
  private var request: Task<Void, Never>?

  func start() {
    guard !active else { return }
    active = true
    request = Task {
      let allowed = await AVCaptureDevice.requestAccess(for: .audio)
      guard !Task.isCancelled else { return }
      do {
        guard allowed else {
          throw VaultIssue("Allow microphone access for Cairn in Settings to record audio.")
        }
        #if os(iOS)
          let session = AVAudioSession.sharedInstance()
          try session.setCategory(.playAndRecord, options: .defaultToSpeaker)
          try session.setActive(true)
        #endif
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
        temporary = url
        let input = try AVAudioRecorder(
          url: url,
          settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000,
          ])
        guard input.record(forDuration: 1800) else {
          throw VaultIssue("Couldn’t start recording. Check your microphone.")
        }
        recorder = input
        started = Date()
      } catch {
        cancel()
        issue = error.localizedDescription
      }
    }
  }

  func cancel() {
    request?.cancel()
    stopInput()
    if let temporary { try? FileManager.default.removeItem(at: temporary) }
    temporary = nil
    active = false
  }

  private func stopInput() {
    recorder?.stop()
    recorder = nil
    started = nil
    #if os(iOS)
      if temporary != nil {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      }
    #endif
  }

  func finish(_ insert: (Data) throws -> Void) {
    guard let temporary else {
      cancel()
      return
    }
    stopInput()
    do {
      let data = try Data(contentsOf: temporary)
      guard try AVAudioPlayer(data: data).duration > 0 else {
        throw VaultIssue("Recording is empty.")
      }
      try insert(data)
      cancel()
    } catch { issue = error.localizedDescription }
  }

  var shouldFinish: Bool {
    guard let recorder else { return false }
    return !recorder.isRecording || recorder.currentTime >= 1800
  }
}

struct RecordingBar: View {
  @ObservedObject var recorder: NoteRecorder
  let insert: (Data) throws -> Void
  @Environment(\.scenePhase) private var phase
  var body: some View {
    HStack {
      if let start = recorder.started {
        Image(systemName: "record.circle.fill").foregroundStyle(.red)
        Text(start, style: .timer).monospacedDigit()
        Button("Stop and insert") { recorder.finish(insert) }
      } else if recorder.canRetry {
        Button("Retry insert") { recorder.finish(insert) }
      } else {
        Text("Waiting for microphone…")
      }
      Spacer()
      Button("Cancel", role: .cancel) { recorder.cancel() }
    }.padding(8)
      .task {
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(1)) } catch { return }
          if recorder.shouldFinish { recorder.finish(insert) }
        }
      }
      .onChange(of: phase) { _, phase in
        if phase == .background, recorder.started != nil { recorder.finish(insert) }
      }
  }
}

struct RecordingPlayer: View {
  let disk: VaultDisk
  let path: String
  @State private var player: AVAudioPlayer?
  @State private var playing = false
  @State private var failed = false
  var body: some View {
    Button {
      playing.toggle()
    } label: {
      Label(
        failed ? "Retry audio" : playing ? "Pause" : "Play recording",
        systemImage: playing ? "pause.circle.fill" : "play.circle.fill")
    }.help(path)
      .task(id: playing) {
        guard playing else {
          player?.pause()
          return
        }
        if player == nil {
          let data = await Task.detached { [disk, path] in
            try? disk.file(path).read(limit: InkDocument.byteLimit)
          }.value
          guard !Task.isCancelled else { return }
          player = data.flatMap { try? AVAudioPlayer(data: $0) }
        }
        guard let player, player.play() else {
          failed = true
          playing = false
          return
        }
        failed = false
        while player.isPlaying {
          do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        }
        playing = false
        self.player = nil
      }
      .onDisappear {
        player?.stop()
        playing = false
      }
  }
}
