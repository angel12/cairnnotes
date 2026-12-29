import SwiftUI

extension NotePoint {
  var fold: NSRange? {
    guard kind == .heading || kind == .item, end > body else { return nil }
    return NSRange(location: Int(body), length: Int(end - body))
  }
}

struct NoteOutline: View {
  let source: String
  let initial: Set<NSRange>
  let apply: (Set<NSRange>, Int?) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var folds: Set<NSRange> = []
  @State private var points: [NotePoint]?
  @State private var kind = PointKind.heading

  var body: some View {
    NavigationStack {
      VStack {
        Picker("Show", selection: $kind) {
          Text("Headings").tag(PointKind.heading)
          Text("Lists").tag(PointKind.item)
          Text("Footnotes").tag(PointKind.definition)
        }.pickerStyle(.segmented).padding(.horizontal)
        if let points {
          let filtered = points.filter {
            $0.kind == kind || (kind == .definition && $0.kind == .reference)
          }
          if filtered.isEmpty {
            ContentUnavailableView("No entries", systemImage: "list.bullet")
          } else {
            List(Array(filtered.enumerated()), id: \.offset) { index, point in
              HStack {
                if let range = point.fold {
                  Button(
                    folds.contains(range) ? "Expand" : "Fold",
                    systemImage: folds.contains(range) ? "chevron.right" : "chevron.down"
                  ) {
                    if !folds.insert(range).inserted { folds.remove(range) }
                  }.labelStyle(.iconOnly).frame(width: 32)
                }
                Button {
                  apply(folds, Int(point.start))
                  dismiss()
                } label: {
                  VStack(alignment: .leading) {
                    Text(verbatim: point.label.isEmpty ? "Untitled" : point.label).lineLimit(2)
                    if kind == .definition {
                      Text(
                        point.kind == .reference ? "Reference · entry \(index + 1)" : "Definition"
                      ).font(.caption).foregroundStyle(.secondary)
                    }
                  }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
              }.padding(.leading, CGFloat(max(0, min(6, Int(point.level)) - 1)) * 12)
                .buttonStyle(.borderless)
            }
          }
        } else {
          ProgressView()
        }
      }
      .navigationTitle("Outline")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Expand all") { folds.removeAll() }.disabled(folds.isEmpty)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") {
            apply(folds, nil)
            dismiss()
          }
        }
      }
    }
    .task {
      folds = initial
      points = await Task.detached { [source] in noteStructure(source: source) }.value
    }
    #if os(macOS)
      .frame(minWidth: 380, minHeight: 420)
    #endif
  }
}

extension EditorSession {
  @discardableResult
  func expandFolds(at range: NSRange) -> Bool {
    guard presentation.folds.contains(where: { $0.covers(range) }) else { return false }
    presentation.folds = presentation.folds.filter { !$0.covers(range) }
    refresh()
    return true
  }

  func followFootnote(at offset: Int) -> NSRange? {
    let source = liveText
    let text = source as NSString
    guard !liveComposing, offset >= 0, offset < text.length,
      text.substring(with: text.lineRange(for: NSRange(location: offset, length: 0))).contains("[^")
    else { return nil }
    let points = noteStructure(source: source)
    guard
      let ref = points.first(where: {
        $0.kind == .reference && offset >= $0.start && offset < $0.end
      }),
      let definition = points.first(where: {
        $0.kind == .definition && $0.label.caseInsensitiveCompare(ref.label) == .orderedSame
      })
    else { return nil }
    reveal(NSRange(location: Int(definition.start), length: 0))
    return NSRange(location: Int(ref.start), length: Int(ref.end - ref.start))
  }

  func applyOutline(_ folds: Set<NSRange>, jump: Int?, source: String) {
    guard !liveComposing, source.utf8.elementsEqual(liveText.utf8) else { return }
    if let jump { reveal(NSRange(location: jump, length: 0)) }
    // Move a caret that would otherwise be left inside invisible text.
    if jump == nil, let first = folds.filter({ $0.covers(liveSelection) }).map(\.location).min() {
      let previous = (source as NSString).rangeOfComposedCharacterSequence(at: first - 1)
      liveSelection = NSRange(location: previous.location, length: 0)
    }
    presentation.folds = folds.filter { !$0.covers(liveSelection) }
    refresh()
  }
}

extension NSRange {
  func covers(_ selection: NSRange) -> Bool {
    NSLocationInRange(selection.location, self) || NSIntersectionRange(self, selection).length > 0
  }
}
