import SwiftUI

// Only replace frontmatter. Unedited rows keep their original spelling and comments.
struct Properties: Identifiable {
  let id = UUID()
  enum Kind: String, CaseIterable { case text, number, checkbox, date, list }
  struct Field: Identifiable {
    let id = UUID()
    var key = ""
    var kind = Kind.text
    var value = ""
    var suffix = ""

    func validateKey() throws {
      guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || "_- ".contains($0) }),
        key == key.trimmingCharacters(in: .whitespaces),
        !key.hasPrefix("- ") && key != "-" && key != "---"
      else {
        throw VaultIssue(
          "Use a property name with letters, numbers, spaces, underscores or hyphens.")
      }
    }

    func encoded() throws -> String {
      try validateKey()
      let encoder = JSONEncoder()
      encoder.outputFormatting = .withoutEscapingSlashes
      let encoded: String
      switch kind {
      case .text: encoded = String(decoding: try encoder.encode(value), as: UTF8.self)
      case .number:
        guard value.wholeMatch(of: #/-?(0|[1-9][0-9]*)(\.[0-9]+)?/#) != nil else {
          throw VaultIssue("Enter a decimal number for " + key)
        }
        encoded = value
      case .checkbox: encoded = value == "true" ? "true" : "false"
      case .date:
        guard Self.validDate(value) else { throw VaultIssue("Use YYYY-MM-DD for " + key) }
        encoded = value
      case .list:
        let items = value.components(separatedBy: ",").map {
          $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        encoded = String(decoding: try encoder.encode(items), as: UTF8.self)
      }
      return key + ": " + encoded + suffix
    }

    private static let dayFormatter: DateFormatter = {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = TimeZone(secondsFromGMT: 0)
      formatter.dateFormat = "yyyy-MM-dd"
      return formatter
    }()

    static func validDate(_ value: String) -> Bool {
      guard value.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) != nil else { return false }
      return dayFormatter.date(from: value) != nil
    }
  }

  var fields: [Field] = []
  private var rows: [(UUID?, String)] = []
  private var original: [UUID: Field] = [:]
  private var newline = "\n"
  private var closing = "---\n"
  private(set) var header = ""
  var length: Int { header.utf16.count }
  private static let unsupported = VaultIssue(
    "Edit this frontmatter in Source. The form supports simple, single-line properties.")

  init(_ source: String) throws {
    let first = source.prefix(while: { !$0.isNewline })
    if source.hasPrefix("\u{feff}") || first.hasPrefix("--- #") { throw Self.unsupported }
    if source.dropFirst(first.count).first == "\r\n" { newline = "\r\n" }
    closing = "---" + newline
    guard first.trimmingCharacters(in: .whitespaces) == "---" else { return }
    guard first == "---" else { throw Self.unsupported }
    var remaining = source.dropFirst(3)
    guard remaining.first == Character(newline) else { throw Self.unsupported }
    remaining.removeFirst()
    var keys = Set<String>()
    while !remaining.isEmpty {
      let line = String(remaining.prefix(while: { !$0.isNewline }))
      remaining.removeFirst(line.count)
      let ending = remaining.first.map(String.init) ?? ""
      guard ending.isEmpty || ending == newline else { throw Self.unsupported }
      if !ending.isEmpty { remaining.removeFirst() }
      if line == "---" {
        closing = line + ending
        header = String(source[..<remaining.startIndex])
        return
      }
      if line.isEmpty || line.hasPrefix("#") {
        rows.append((nil, line))
        continue
      }
      guard let colon = line.firstIndex(of: ":") else { throw Self.unsupported }
      let key = String(line[..<colon])
      guard keys.insert(key.lowercased()).inserted else { throw Self.unsupported }
      var field = Field(key: key)
      var value = String(line[line.index(after: colon)...])
      guard value.isEmpty || value.hasPrefix(" ") else { throw Self.unsupported }
      // Separate YAML comments only outside double-quoted strings, keeping whitespace.
      var quoted = false
      var escaped = false
      var whitespace: String.Index?
      for i in value.indices {
        let c = value[i]
        if !quoted && (c == " " || c == "\t") {
          if whitespace == nil { whitespace = i }
          continue
        }
        if c == "#", let whitespace {
          field.suffix = String(value[whitespace...])
          value = String(value[..<whitespace])
          break
        }
        whitespace = nil
        if escaped {
          escaped = false
        } else if quoted && c == "\\" {
          escaped = true
        } else if c == "\"" {
          quoted.toggle()
        }
      }
      guard !quoted else { throw Self.unsupported }
      value = value.trimmingCharacters(in: .whitespaces)
      field.value = value
      if value.hasPrefix("\"") {
        guard let decoded = try? JSONDecoder().decode(String.self, from: Data(value.utf8)) else {
          throw Self.unsupported
        }
        field.value = decoded
      } else if value.hasPrefix("[") && value.hasSuffix("]") {
        let items = String(value.dropFirst().dropLast())
        if let decoded = try? JSONDecoder().decode([String].self, from: Data(value.utf8)) {
          guard !decoded.contains(where: { $0.contains(",") }) else { throw Self.unsupported }
          field.value = decoded.joined(separator: ", ")
        } else {
          guard items.allSatisfy({ $0.isLetter || $0.isNumber || " _-,/.".contains($0) }) else {
            throw Self.unsupported
          }
          field.value = items
        }
        field.kind = .list
      } else if ["true", "false"].contains(value) {
        field.kind = .checkbox
      } else if Field.validDate(value) {
        field.kind = .date
      } else if value.wholeMatch(of: #/-?(0|[1-9][0-9]*)(\.[0-9]+)?/#) != nil {
        field.kind = .number
      } else if let first = value.first, "'|>!&*{[%@".contains(first) {
        throw Self.unsupported
      }
      try field.validateKey()
      fields.append(field)
      rows.append((field.id, line))
      original[field.id] = field
    }
    throw Self.unsupported
  }

  func rendered() throws -> String {
    if length == 0 && fields.isEmpty { return "" }
    var keys = Set<String>()
    var edited: [UUID: String] = [:]
    for field in fields {
      guard keys.insert(field.key.lowercased()).inserted else {
        throw VaultIssue("Duplicate property name · " + field.key)
      }
      let old = original[field.id]
      try field.validateKey()
      if old?.kind != field.kind || old?.value != field.value {
        edited[field.id] = try field.encoded()
      }
    }
    let kept = Dictionary(uniqueKeysWithValues: fields.map { ($0.id, $0) })
    var lines = ["---"]
    for (id, line) in rows {
      if let id {
        guard let field = kept[id], let old = original[id] else { continue }
        // A rename must preserve the exact YAML token, including null and typed list items.
        lines.append(edited[id] ?? (field.key + line.dropFirst(old.key.count)))
      } else {
        lines.append(line)
      }
    }
    for field in fields where original[field.id] == nil {
      if let line = edited[field.id] { lines.append(line) }
    }
    return lines.joined(separator: newline) + newline + closing
  }
}

struct PropertySheet: View {
  @State var properties: Properties
  let apply: (String, Int) -> Void
  @State private var error: String?
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      Form {
        ForEach($properties.fields) { $field in
          Section {
            HStack {
              TextField("Property name", text: $field.key)
              Button(role: .destructive) {
                let id = field.id
                properties.fields.removeAll { $0.id == id }
              } label: {
                Label("Remove property", systemImage: "trash").labelStyle(.iconOnly)
              }.buttonStyle(.borderless)
            }
            Picker("Type", selection: $field.kind) {
              ForEach(Properties.Kind.allCases, id: \.self) {
                Text($0.rawValue.capitalized).tag($0)
              }
            }
            if field.kind == .checkbox {
              Toggle(
                "Checked",
                isOn: Binding(
                  get: { field.value == "true" }, set: { field.value = $0 ? "true" : "false" }))
            } else {
              TextField(
                field.kind == .list
                  ? "Comma-separated values" : field.kind == .date ? "YYYY-MM-DD" : "Value",
                text: $field.value)
            }
          }
        }
        Button("Add property", systemImage: "plus") { properties.fields.append(.init()) }
        if let error { Text(error).foregroundStyle(.red) }
      }.formStyle(.grouped)
        .navigationTitle("Properties")
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
          ToolbarItem(placement: .confirmationAction) {
            Button("Apply") {
              do {
                apply(try properties.rendered(), properties.length)
                dismiss()
              } catch { self.error = error.localizedDescription }
            }
          }
        }
    }.frame(minWidth: 310, minHeight: 390)
  }
}
