import CoreGraphics
import Foundation

extension InkDocument.Page {
  // Infinite canvases grow independently at each edge. Coordinates stay absolute.
  mutating func includeCanvas(_ rect: CGRect) {
    guard isInfinite else { return }
    let expanded = bounds.union(rect)
    if expanded.minX < bounds.minX { canvasLeft = expanded.minX }
    if expanded.minY < bounds.minY { canvasTop = expanded.minY }
    width = expanded.width
    height = expanded.height
  }
}

/// Only additions made in this editor lifetime can be undone. A remote
/// snapshot supplies the layer order of every already committed stroke.
struct InkContributions: Sendable {
  struct Group: Sendable {
    let page: String
    let bounds: CGRect
    let strokes: [InkDocument.Stroke]
  }

  private var groups = [Group]()
  private var undone = [Group]()
  private var removed = [String: InkDocument.Stroke]()
  var canUndo: Bool { !groups.isEmpty }
  var canRedo: Bool { !undone.isEmpty }

  @discardableResult
  mutating func record(from old: InkDocument, to new: InkDocument, index: Int) throws
    -> [InkDocument.Stroke]
  {
    guard new.pages.indices.contains(index) else { throw InkError.unsupported }
    let before = old.pages[index].strokes
    let after = new.pages[index].strokes
    var stripped = new
    guard after.count > before.count,
      after.starts(with: before)
    else { throw InkError.unsupported }
    stripped.pages[index].strokes = before
    var expected = old
    expected.pages[index].includeCanvas(new.pages[index].bounds)
    guard stripped == expected else { throw InkError.unsupported }
    let strokes = Array(after.dropFirst(before.count))
    guard strokes.allSatisfy({ removed[$0.id] == nil }) else { throw InkError.invalid }
    groups.append(
      Group(page: old.pages[index].id, bounds: new.pages[index].bounds, strokes: strokes))
    undone.removeAll()
    return strokes
  }

  mutating func step(redo: Bool) -> Group? {
    if redo {
      guard let group = undone.popLast() else { return nil }
      for stroke in group.strokes { removed[stroke.id] = nil }
      groups.append(group)
      return group
    }
    guard let group = groups.popLast() else { return nil }
    for stroke in group.strokes { removed[stroke.id] = stroke }
    undone.append(group)
    return group
  }

  /// Replay is idempotent even after losing an acknowledgement. Never use an
  /// ID collision to silently replace another drawing or another writer's ink.
  func applying(to source: InkDocument) throws -> InkDocument {
    var result = source
    var existing = [String: (String, InkDocument.Stroke)]()
    for i in source.pages.indices {
      let page = source.pages[i]
      result.pages[i].strokes = try page.strokes.filter { stroke in
        if let original = removed[stroke.id] {
          guard stroke == original else { throw InkError.invalid }
          return false
        }
        existing[stroke.id] = (page.id, stroke)
        return true
      }
    }
    for group in groups {
      guard let i = result.pages.firstIndex(where: { $0.id == group.page }) else {
        throw InkError.unsupported
      }
      result.pages[i].includeCanvas(group.bounds)
      for stroke in group.strokes {
        if let (page, prior) = existing[stroke.id] {
          guard page == group.page, prior == stroke else { throw InkError.invalid }
        } else {
          result.pages[i].strokes.append(stroke)
        }
      }
    }
    try result.validate(previous: source)
    return result
  }
}
