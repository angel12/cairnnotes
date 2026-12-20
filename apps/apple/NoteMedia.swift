import AVFoundation
import Combine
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

struct RecordingClip {
  let data: Data
  let id: String

  init(draft: URL) throws {
    data = try Data(contentsOf: draft, options: .mappedIfSafe)
    guard !data.isEmpty, data.count <= InkDocument.byteLimit else {
      throw VaultIssue("Recordings must contain data and fit within 16 MiB.")
    }
    guard try AVAudioFile(forReading: draft).length > 0 else {
      throw VaultIssue("Recording is empty.")
    }
    // Older drafts used a content-based filename in the vault.
    id =
      UUID(uuidString: draft.deletingPathExtension().pathExtension)?.uuidString
      ?? VaultDisk.digest(data)
  }

  // Stage the bytes under a hidden name until the note or drawing draft accepts the embed.
  // Never remove a published file: other notes can already reference it.
  func install(in disk: VaultDisk, beside path: String, persist: (String) throws -> Void) throws
    -> String
  {
    let name = "Recording-" + id + ".m4a"
    let relative = ((path as NSString).deletingLastPathComponent as NSString)
      .appendingPathComponent(name)
    let embed = "![[" + name + "]]"
    let target = try disk.file(relative)
    if FileManager.default.fileExists(atPath: target.url.path) {
      guard try target.read(limit: InkDocument.byteLimit) == data else {
        throw VaultIssue(
          "Another file already uses " + relative
            + ". Move it before retrying. Your recording is still in recovery.")
      }
      try persist(embed)
    } else {
      try disk.installNew(relative, data: data) { try persist(embed) }
    }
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
    #if os(iOS)
      let session = AVAudioSession.sharedInstance()
      do {
        if session.category == .record { try session.setCategory(.soloAmbient) }
        try session.setActive(true)
      } catch { return false }
    #endif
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
  private var handoff: AnyCancellable?
  private static let released = Notification.Name("CairnRecordingReleased")
  private static let owners = NSMapTable<NSURL, NoteRecorder>.strongToWeakObjects()

  static func stopForTermination() {
    for case let owner as NoteRecorder in owners.objectEnumerator()?.allObjects ?? [] {
      owner.leave(notify: false)
    }
  }

  private func claim(_ url: URL) -> Bool {
    guard Self.owners.object(forKey: url as NSURL) == nil else { return false }
    Self.owners.setObject(self, forKey: url as NSURL)
    draft = url
    return true
  }

  func observe(_ disk: VaultDisk, path: String) {
    handoff = NotificationCenter.default.publisher(for: Self.released).sink { [weak self] event in
      guard let self, event.object as? NoteRecorder !== self,
        let url = event.userInfo?["draft"] as? URL,
        url == (try? disk.recordingDraft(path))
      else { return }
      self.recover(disk, path: path)
    }
    recover(disk, path: path)
  }

  func close() {
    handoff = nil
    leave()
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
            "This recording is open in another window. Finish it there or close that window to recover it here."
          )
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
          guard input.prepareToRecord() else {
            throw VaultIssue("Couldn’t prepare the microphone.")
          }
          try VaultDisk.protectRecording(url)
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
      if flag { completed = true } else { encodingFailed() }
    }
  }

  nonisolated func audioRecorderEncodeErrorDidOccur(_ input: AVAudioRecorder, error: Error?) {
    Task { @MainActor in
      if input === recorder { encodingFailed() }
    }
  }

  private func encodingFailed() {
    stopInput()
    issue = "Recording stopped unexpectedly. Retry insertion to keep the audio captured so far."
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
  func leave(notify: Bool = true) {
    request?.cancel()
    stopInput()
    let released = draft
    if let released { Self.owners.removeObject(forKey: released as NSURL) }
    draft = nil
    active = false
    completed = false
    if notify, let released, FileManager.default.fileExists(atPath: released.path) {
      NotificationCenter.default.post(
        name: Self.released, object: self, userInfo: ["draft": released])
    }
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

  func finish(_ insert: (RecordingClip) throws -> Void) {
    guard let draft else { return }
    #if os(iOS)
      let lease = DraftBackgroundTime()
      defer { lease.end() }
    #endif
    stopInput()
    completed = false
    do {
      try insert(RecordingClip(draft: draft))
      try FileManager.default.removeItem(at: draft)
      leave()
    } catch { issue = error.localizedDescription }
  }
}

struct RecordingBar: View {
  @ObservedObject var recorder: NoteRecorder
  let insert: (RecordingClip) throws -> Void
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
        if completed && recorder.completed { recorder.finish(insert) }
      }
      .onChange(of: phase) { _, phase in
        if phase == .background {
          if recorder.started != nil || recorder.completed {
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
            // Do not auto-retry a different take that the user has left pending.
            if recorder.started != nil { recorder.finish(insert) }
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
      .onChange(of: audio.recording) { _, recording in
        if recording {
          player?.stop()
          player = nil
          playing = false
        }
        failed = false
      }
      .task(id: playing) {
        guard playing else {
          player?.pause()
          return
        }
        if player == nil {
          let data = await Task.detached { [disk, path] in
            try? disk.file(path).read(limit: InkDocument.byteLimit)
          }.value
          guard !Task.isCancelled, !audio.recording else {
            if audio.recording { playing = false }
            return
          }
          player = data.flatMap { try? AVAudioPlayer(data: $0) }
        }
        guard !audio.recording else {
          playing = false
          return
        }
        guard let player, audio.play(player) else {
          self.player = nil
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
