import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension VaultDisk {
  func addMedia(_ data: Data, beside path: String, audio: Bool) throws -> String {
    guard !data.isEmpty, data.count <= InkDocument.byteLimit else {
      throw VaultIssue("Attachments must contain data and fit within 16 MiB.")
    }
    // Retrying a failed note write must not create another copy of the clip.
    let name =
      audio ? "Recording-" + Self.digest(data) + ".m4a" : "Photo-" + UUID().uuidString + ".jpg"
    let relative = ((path as NSString).deletingLastPathComponent as NSString)
      .appendingPathComponent(name)
    if audio, let existing = try? file(relative).read(limit: InkDocument.byteLimit),
      existing == data
    {
      return relative
    }
    try installNew(relative, data: data)
    return relative
  }
}

extension InkDocument.Box {
  var mediaLink: NoteLink? {
    guard markdown == true, text.hasPrefix("![["), text.hasSuffix("]]"),
      !text.dropFirst(3).dropLast(2).contains("]"),
      let link = noteLinks(source: text).first, link.embed
    else { return nil }
    return link
  }

  func media(in index: VaultIndex, from path: String) -> String? {
    guard let link = mediaLink, let target = index.target(link, from: path),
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

  static func load(_ disk: VaultDisk, path: String) async -> CGImage? {
    await Task.detached {
      (try? disk.file(path).read(limit: InkDocument.byteLimit)).flatMap(thumbnail)
    }.value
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
    let ratio = min(1, 320 / CGFloat(max(image.width, image.height)))
    return (
      bytes as Data,
      CGSize(width: CGFloat(image.width) * ratio, height: CGFloat(image.height) * ratio)
    )
  }
}

struct InkPhoto: View {
  let disk: VaultDisk
  let path: String
  @State private var image: CGImage?

  var body: some View {
    Group {
      if let image {
        Image(decorative: image, scale: 1).resizable().scaledToFit().accessibilityLabel(path)
      } else {
        Label(path, systemImage: "photo")
      }
    }.task(id: path) {
      image = nil
      let result = await NotePhoto.load(disk, path: path)
      if !Task.isCancelled { image = result }
    }
  }
}

// The system audio session is shared by every window.
@MainActor final class NoteAudio: ObservableObject {
  static let shared = NoteAudio()
  @Published private(set) var recording = false
  private weak var player: AVAudioPlayer?
  #if os(iOS)
    private var previous:
      (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
  #endif

  func play(_ next: AVAudioPlayer) -> Bool {
    guard !recording else { return false }
    player?.stop()
    player = next
    return next.play()
  }

  func begin() throws {
    guard !recording else { throw VaultIssue("Another window is recording.") }
    player?.stop()
    player = nil
    #if os(iOS)
      let session = AVAudioSession.sharedInstance()
      previous = (session.category, session.mode, session.categoryOptions)
      do {
        try session.setActive(false)
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
      } catch {
        end()
        throw error
      }
    #endif
    recording = true
  }

  func end() {
    #if os(iOS)
      if let previous {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
        self.previous = nil
      }
    #endif
    recording = false
  }
}

@MainActor final class NoteRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
  @Published private(set) var active = false
  @Published private(set) var started: Date?
  @Published private(set) var completed = false
  @Published var issue: String?
  var canRetry: Bool { draft != nil && recorder == nil }
  private var recorder: AVAudioRecorder?
  private var draft: URL?
  private var request: Task<Void, Never>?
  private static let owners = NSMapTable<NSURL, NoteRecorder>.strongToWeakObjects()

  static func stopForTermination() {
    for case let owner as NoteRecorder in owners.objectEnumerator()?.allObjects ?? [] {
      owner.leave()
    }
  }

  private func claim(_ url: URL) -> Bool {
    guard Self.owners.object(forKey: url as NSURL) == nil else { return false }
    Self.owners.setObject(self, forKey: url as NSURL)
    draft = url
    return true
  }

  func recover(_ disk: VaultDisk, path: String) {
    guard !active, let url = try? disk.recordingDraft(path),
      FileManager.default.fileExists(atPath: url.path), claim(url)
    else { return }
    active = true
  }

  func start(_ disk: VaultDisk, path: String) {
    guard !active else { return }
    recover(disk, path: path)
    guard !active else { return }
    active = true
    request = Task {
      let allowed = await AVCaptureDevice.requestAccess(for: .audio)
      guard !Task.isCancelled else { return }
      do {
        guard allowed else {
          throw VaultIssue("Allow microphone access for Cairn in Settings to record audio.")
        }
        let url = try disk.recordingDraft(path, create: true)
        guard !FileManager.default.fileExists(atPath: url.path), claim(url) else {
          throw VaultIssue(
            "A recording for this note is already open. Reopen the note to recover it.")
        }
        try NoteAudio.shared.begin()
        do {
          let input = try AVAudioRecorder(
            url: url,
            settings: [
              AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
              AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000,
            ])
          input.delegate = self
          guard input.record(forDuration: 1800) else {
            throw VaultIssue("Couldn’t start recording. Check your microphone.")
          }
          recorder = input
          started = Date()
        } catch {
          NoteAudio.shared.end()
          throw error
        }
      } catch {
        cancel()
        issue = error.localizedDescription
      }
    }
  }

  nonisolated func audioRecorderDidFinishRecording(
    _ input: AVAudioRecorder, successfully flag: Bool
  ) {
    Task { @MainActor in
      guard input === recorder else { return }
      if flag { completed = true } else { interrupted() }
    }
  }

  nonisolated func audioRecorderEncodeErrorDidOccur(_ input: AVAudioRecorder, error: Error?) {
    Task { @MainActor in
      if input === recorder { interrupted() }
    }
  }

  func interrupted() {
    guard recorder != nil else { return }
    stopInput()
    issue = "Recording interrupted. Retry insertion to keep the audio captured so far."
  }

  private func stopInput() {
    guard let input = recorder else { return }
    recorder = nil
    input.delegate = nil
    input.stop()
    NoteAudio.shared.end()
    started = nil
    completed = false
  }

  // Closing a window releases ownership. The next editor for this note can recover the file.
  func leave() {
    request?.cancel()
    stopInput()
    if let draft { Self.owners.removeObject(forKey: draft as NSURL) }
    draft = nil
    active = false
  }

  func cancel() {
    stopInput()
    if let draft, FileManager.default.fileExists(atPath: draft.path) {
      do { try FileManager.default.removeItem(at: draft) } catch {
        issue = error.localizedDescription
        return
      }
    }
    leave()
  }

  func finish(_ insert: (Data) throws -> Void) {
    guard let draft else { return }
    #if os(iOS)
      let lease = DraftBackgroundTime()
      defer { lease.end() }
    #endif
    stopInput()
    do {
      let data = try Data(contentsOf: draft, options: .mappedIfSafe)
      guard try AVAudioFile(forReading: draft).length > 0 else {
        throw VaultIssue("Recording is empty.")
      }
      try insert(data)
      try FileManager.default.removeItem(at: draft)
      leave()
    } catch { issue = error.localizedDescription }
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
        Button("Keep for later") { recorder.leave() }.help(
          "Recover this recording when you reopen the editor")
      } else {
        Text("Waiting for microphone…")
      }
      Spacer()
      Button("Cancel", role: .cancel) { recorder.cancel() }
    }.padding(8)
      .onChange(of: recorder.completed) { _, completed in
        if completed { recorder.finish(insert) }
      }
      .onChange(of: phase) { _, phase in
        if phase == .background {
          if recorder.started != nil {
            recorder.finish(insert)
          } else if !recorder.canRetry {
            recorder.leave()
          }
        }
      }
      #if os(iOS)
        .onReceive(
          NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
        ) { note in
          if (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
            == AVAudioSession.InterruptionType.began.rawValue
          {
            recorder.interrupted()
          }
        }
      #endif
  }
}

struct RecordingPlayer: View {
  @ObservedObject private var audio = NoteAudio.shared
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
    }.help(path).disabled(audio.recording)
      .onChange(of: audio.recording) { _, recording in if recording { playing = false } }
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
        guard let player, audio.play(player) else {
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
