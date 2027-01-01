import SwiftUI

/// A to-do's due day, stored in the note as `YYYY-MM-DD`. It has no time or time zone.
enum DueDate {
  static let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = .autoupdatingCurrent
    calendar.timeZone = .autoupdatingCurrent
    return calendar
  }()

  static func text(_ day: Date, in calendar: Calendar = calendar) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: day)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  /// Noon, because some time zones skip midnight when clocks change.
  static func day(_ text: String, in calendar: Calendar = calendar) -> Date? {
    let parts = text.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return calendar.date(
      from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
  }

  static func adding(_ days: Int, to day: Date, in calendar: Calendar = calendar) -> Date {
    calendar.date(byAdding: .day, value: days, to: day) ?? day
  }

  static func label(_ due: String, now: Date = Date()) -> String {
    for (days, name) in [(0, "Today"), (1, "Tomorrow"), (-1, "Yesterday")]
    where due == text(adding(days, to: now)) { return name }
    guard let day = day(due) else { return due }
    var style = Date.FormatStyle(calendar: calendar).weekday(.abbreviated).month(.abbreviated).day()
    if due.prefix(4) != text(now).prefix(4) { style = style.year() }
    return day.formatted(style)
  }
}

enum DueFilter: String, CaseIterable {
  case any = "Any date"
  case overdue = "Overdue"
  case today = "Due today"
  case week = "Next 7 days"
  case none = "No due date"

  /// Dates in this format sort as text.
  func includes(_ due: String?, now: Date = Date()) -> Bool {
    let today = DueDate.text(now)
    switch self {
    case .any: return true
    case .none: return due == nil
    case .overdue: return due.map { $0 < today } ?? false
    case .today: return due == today
    case .week:
      let end = DueDate.text(DueDate.adding(7, to: now))
      return due.map { today <= $0 && $0 <= end } ?? false
    }
  }
}

extension Todo {
  /// The edit that sets or, with nil, removes the due date.
  func dueEdit(_ due: String?) throws -> TaskEdit {
    do { return try setTaskDue(source: source, marker: task.marker, due: due) } catch {
      if case Failure.Invalid(let reason) = error { throw VaultIssue(reason) }
      throw error
    }
  }
}

extension TaskEdit {
  var range: NSRange { NSRange(location: Int(start), length: Int(length)) }

  /// Where an offset in the old text is after the edit.
  func moved(_ offset: Int) -> Int {
    if offset <= range.location { return offset }
    if offset < NSMaxRange(range) { return range.location }
    return offset - range.length + text.utf16.count
  }
}

extension EditorSession {
  /// The to-do on the caret's line.
  func todoAtCaret(path: String) -> Todo? {
    let source = liveText
    let note = source as NSString
    let line = note.lineRange(for: NSRange(location: liveSelection.location, length: 0))
    return noteTasks(source: source).first { NSLocationInRange(Int($0.marker), line) }
      .map { Todo(path: path, task: $0, source: source) }
  }

  /// One undoable edit that leaves the caret beside the same text.
  func apply(_ edit: TaskEdit) {
    let caret = liveSelection
    // A folded range rejects its first edit.
    expandFolds(at: edit.range)
    insert(edit.text, at: edit.range)
    let start = edit.moved(caret.location)
    liveSelection = NSRange(location: start, length: edit.moved(NSMaxRange(caret)) - start)
  }
}

struct DuePicker: View {
  let todo: Todo
  let apply: (String?) -> Void
  @State private var day: Date
  @Environment(\.dismiss) private var dismiss

  init(todo: Todo, apply: @escaping (String?) -> Void) {
    self.todo = todo
    self.apply = apply
    _day = State(initialValue: todo.task.due.flatMap { DueDate.day($0) } ?? Date())
  }

  private func choose(_ due: String?) {
    dismiss()
    apply(due)
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Text(verbatim: todo.task.text.isEmpty ? "Untitled" : todo.task.text).lineLimit(3)
            .foregroundStyle(.secondary)
          HStack {
            ForEach([(0, "Today"), (1, "Tomorrow"), (7, "In a week")], id: \.0) { days, name in
              Button(name) { choose(DueDate.text(DueDate.adding(days, to: Date()))) }
            }
          }.buttonStyle(.bordered)
          DatePicker("Due date", selection: $day, displayedComponents: .date)
            .datePickerStyle(.graphical).labelsHidden()
            .environment(\.calendar, DueDate.calendar)
          if todo.task.due != nil {
            Button("Remove due date", systemImage: "trash", role: .destructive) { choose(nil) }
          }
        }.padding().frame(maxWidth: .infinity, alignment: .leading)
      }
      .navigationTitle("Due date")
      .inlineTitleOnMobile()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Set") { choose(DueDate.text(day)) }
        }
      }
    }.frame(minWidth: 320, minHeight: 440)
  }
}
