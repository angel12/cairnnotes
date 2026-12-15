import Foundation

/// One atomic splice per affected page. The unchanged prefix and suffix stay
/// on the receiver, including their original samples and layer order.
struct InkChange: Codable {
  struct Splice: Codable {
    let page: String
    let offset: Int
    let removed: [String]
    let inserted: [InkDocument.Stroke]
  }

  let pages: [Splice]

  static func diff(from old: InkDocument, to new: InkDocument) -> Self? {
    guard old.format == new.format, old.pages.count == new.pages.count else { return nil }
    var pages = [Splice]()
    for (a, b) in zip(old.pages, new.pages) {
      guard a.id == b.id, a.width == b.width, a.height == b.height,
        a.boxes == b.boxes, a.pins == b.pins, a.paperTemplate == b.paperTemplate,
        a.infiniteCanvas == b.infiniteCanvas, a.canvasLeft == b.canvasLeft,
        a.canvasTop == b.canvasTop
      else { return nil }
      let left = a.strokes
      let right = b.strokes
      guard left != right else { continue }
      var start = 0
      while start < min(left.count, right.count), left[start] == right[start] { start += 1 }
      var end = left.count
      var next = right.count
      while end > start, next > start, left[end - 1] == right[next - 1] {
        end -= 1
        next -= 1
      }
      pages.append(
        Splice(
          page: a.id, offset: start, removed: left[start..<end].map(\.id),
          inserted: Array(right[start..<next])))
    }
    return Self(pages: pages)
  }

  func applying(to document: InkDocument) throws -> InkDocument {
    var result = document
    var seen = Set<String>()
    for edit in pages {
      guard seen.insert(edit.page).inserted,
        let i = result.pages.firstIndex(where: { $0.id == edit.page })
      else { throw InkError.invalid }
      let strokes = result.pages[i].strokes
      guard (0...strokes.count).contains(edit.offset),
        edit.removed.count <= strokes.count - edit.offset,
        strokes.dropFirst(edit.offset).prefix(edit.removed.count).map(\.id) == edit.removed
      else { throw InkError.invalid }
      result.pages[i].strokes.replaceSubrange(
        edit.offset..<(edit.offset + edit.removed.count), with: edit.inserted)
    }
    try result.validate(previous: document)
    return result
  }
}

struct InkPreviewFrame: Codable {
  enum Payload: Codable {
    case delta(InkChange)
    case cumulative(InkChange)
    case end
  }
  let session: UUID
  let base: String
  let sequence: Int
  let payload: Payload
}

/// Bound to a single writer and verified saved revision. A new session
/// requires a new projection, so delayed frames cannot revive an old one.
struct InkPreviewProjection {
  private let session: UUID
  private let base: String
  private let saved: InkDocument
  private var highest = 0
  private var ended = false
  private(set) var document: InkDocument?
  private(set) var waiting = true

  init(session: UUID, bytes: Data) throws {
    self.session = session
    base = VaultDisk.digest(bytes)
    saved = try InkDocument.read(bytes)
  }

  mutating func receive(_ frame: InkPreviewFrame) throws {
    guard !ended, frame.session == session, frame.sequence > highest else { return }
    defer { highest = frame.sequence }
    guard frame.base == base else {
      end()
      return
    }
    do {
      switch frame.payload {
      case .end:
        end()
      case .cumulative(let change):
        document = try change.applying(to: saved)
        waiting = false
      case .delta(let change):
        guard !waiting, frame.sequence == highest + 1, let document else {
          waiting = true
          return
        }
        self.document = try change.applying(to: document)
      }
    } catch {
      waiting = true
      throw error
    }
  }

  private mutating func end() {
    ended = true
    document = nil
    waiting = false
  }
}

/// No connection is created unless explicitly attached.
/// A single consumer computes diffs in revision order off the main actor.
final class InkPreviewChannel {
  let id = UUID()
  let frames: AsyncStream<InkPreviewFrame>
  private let input: AsyncStream<InkDocument?>.Continuation

  init(saved: InkDocument, base: String, refreshEvery: Int) {
    let (changes, input) = AsyncStream<InkDocument?>.makeStream(
      bufferingPolicy: .bufferingOldest(16))
    self.input = input
    let (frames, output) = AsyncStream<InkPreviewFrame>.makeStream(
      bufferingPolicy: .bufferingNewest(16))
    self.frames = frames
    Task.detached(priority: .utility) { [id] in
      var previous = saved
      var sequence = 1
      func send(_ payload: InkPreviewFrame.Payload) {
        output.yield(.init(session: id, base: base, sequence: sequence, payload: payload))
        sequence += 1
      }
      send(.cumulative(InkChange(pages: [])))
      for await revision in changes {
        let document = revision ?? previous
        let cumulative = revision == nil || (sequence - 1).isMultiple(of: max(1, refreshEvery))
        guard let change = InkChange.diff(from: cumulative ? saved : previous, to: document)
        else { break }
        send(cumulative ? .cumulative(change) : .delta(change))
        previous = document
      }
      send(.end)
      output.finish()
      input.finish()
    }
  }

  // Never skip an unsupported edit when the producer outruns the worker.
  // A lagging receiver detects gaps and waits for a cumulative frame.
  func submit(_ document: InkDocument) {
    if case .dropped = input.yield(document) { finish() }
  }
  func refresh() { if case .dropped = input.yield(nil) { finish() } }
  func finish() { input.finish() }
  deinit { finish() }
}
