import SwiftUI

// Only replace frontmatter. Unedited rows keep their original spelling and comments.
struct Properties: Identifiable {
  let id = UUID()
  enum Kind: String, CaseIterable {
    case text, number, checkbox, date
    case dateTime = "date & time"
    case list, tags
  }
  struct Field: Identifiable {
    let id = UUID()
    var key = ""
    var kind = Kind.text
    var value = ""
    var suffix = ""
    var block: [Item] = []
    struct Item {
      let raw: String
      let prefix: String
      let value: String
      let comment: String
    }

    var isList: Bool { kind == .list || kind == .tags }

    private var parts: [String] {
      value.components(separatedBy: ",").map {
        $0.trimmingCharacters(in: .whitespaces)
      }.filter { !$0.isEmpty }
    }

    func items(previous: Field?) throws -> [String] {
      guard kind == .tags || key.lowercased() == "tags" else { return parts }
      let existing = Set(previous?.kind == .tags ? previous?.parts ?? [] : [])
      return try parts.map { item in
        if existing.contains(item) { return item }
        let tag = item.hasPrefix("#") ? String(item.dropFirst()) : item
        guard tag.wholeMatch(of: #/[\p{L}\p{N}_-]+(?:/[\p{L}\p{N}_-]+)*/#) != nil,
          !tag.allSatisfy(\.isNumber)
        else { throw VaultIssue("Invalid tag · " + item) }
        return tag
      }
    }

    func renderBlock(_ newline: String, previous: Field?) throws -> String {
      let values = try items(previous: previous)
      // Reserve survivors first so moves retain their YAML type, quoting and comments.
      var positions = Dictionary(grouping: block.indices.reversed()) { Data(block[$0].value.utf8) }
      let matches = values.map { positions[Data($0.utf8)]?.popLast() }
      var remaining = Set(positions.values.joined())
      var lines = [key + ":" + suffix]
      let encoder = JSONEncoder()
      encoder.outputFormatting = .withoutEscapingSlashes
      for (i, value) in values.enumerated() {
        if let match = matches[i] {
          lines.append(block[match].raw)
        } else {
          let old = values.count == block.count && remaining.remove(i) != nil ? block[i] : nil
          let token = String(decoding: try encoder.encode(value), as: UTF8.self)
          lines.append(
            (old?.prefix ?? block.first?.prefix ?? "  - ") + token + (old?.comment ?? ""))
        }
      }
      guard remaining.allSatisfy({ block[$0].comment.isEmpty }) else {
        throw VaultIssue("Remove commented list items in Source to preserve their comments.")
      }
      return values.isEmpty ? key + ": []" + suffix : lines.joined(separator: newline)
    }

    func validateKey() throws {
      guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || "_- ".contains($0) }),
        key == key.trimmingCharacters(in: .whitespaces),
        !key.hasPrefix("- ") && key != "-" && key != "---"
      else {
        throw VaultIssue(
          "Use a property name with letters, numbers, spaces, underscores or hyphens.")
      }
    }

    func encoded(previous: Field? = nil) throws -> String {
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
      case .dateTime:
        guard Self.validTime(value) else {
          throw VaultIssue("Use YYYY-MM-DDTHH:mm or include seconds for " + key)
        }
        encoded = value
      case .tags, .list:
        encoded = String(decoding: try encoder.encode(items(previous: previous)), as: UTF8.self)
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

    static func validTime(_ value: String) -> Bool {
      value.wholeMatch(
        of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9](?::[0-5][0-9])?/#) != nil
        && validDate(String(value.prefix(10)))
    }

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
    "Edit this frontmatter in Source. The form supports simple properties and flat lists.")

  init(_ source: String) throws {
    let first = source.prefix(while: { !$0.isNewline })
    if source.hasPrefix("\u{feff}") || first.firstMatch(of: #/^---[ \t]+#/#) != nil {
      throw Self.unsupported
    }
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
      var rawRow = line
      if value.isEmpty {
        while let next = remaining.first, !next.isNewline {
          let raw = String(remaining.prefix(while: { !$0.isNewline }))
          guard
            let match = raw.wholeMatch(
              of:
                #/( *- +)("(?:[^"\\]|\\.)*"|'(?:[^']|'')*'|[\p{L}\p{N}_./+-][\p{L}\p{N}_./+ -]*?)([ \t]+#.*)?/#
            )
          else { break }
          let token = String(match.2)
          let item: String
          if token.hasPrefix("\"") {
            guard let text = try? JSONDecoder().decode(String.self, from: Data(token.utf8)) else {
              throw Self.unsupported
            }
            item = text
          } else if token.hasPrefix("'") {
            item = String(token.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
          } else {
            guard token != "-", !token.hasPrefix("- ") else { throw Self.unsupported }
            item = token
          }
          guard !item.isEmpty, !item.contains(","), !item.contains(where: \.isNewline),
            item == item.trimmingCharacters(in: .whitespaces),
            field.block.first.map({ $0.prefix == String(match.1) }) ?? true
          else { throw Self.unsupported }
          field.block.append(
            .init(raw: raw, prefix: String(match.1), value: item, comment: String(match.3 ?? "")))
          remaining.removeFirst(raw.count)
          guard remaining.first == Character(newline) else { throw Self.unsupported }
          remaining.removeFirst()
          rawRow += newline + raw
        }
      }
      if !field.block.isEmpty {
        field.kind = key.lowercased() == "tags" ? .tags : .list
        field.value = field.block.map(\.value).joined(separator: ", ")
      } else if value.hasPrefix("\"") {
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
        field.kind = key.lowercased() == "tags" ? .tags : .list
      } else if ["true", "false"].contains(value) {
        field.kind = .checkbox
      } else if Field.validTime(value) {
        field.kind = .dateTime
      } else if Field.validDate(value) {
        field.kind = .date
      } else if value.wholeMatch(of: #/-?(0|[1-9][0-9]*)(\.[0-9]+)?/#) != nil {
        field.kind = .number
      } else if value.contains(": ") || value.hasPrefix("- ") || value.hasPrefix("? ") {
        throw Self.unsupported
      } else if let first = value.first, "'|>!&*{[%@".contains(first) {
        throw Self.unsupported
      }
      try field.validateKey()
      fields.append(field)
      rows.append((field.id, rawRow))
      original[field.id] = field
    }
    throw Self.unsupported
  }

  // Merge raw rows in template order. Destination properties win by name.
  static func insertion(template: String, source: String, selection: NSRange) throws -> (
    String, NSRange
  ) {
    guard let selected = Range(selection, in: source) else { throw unsupported }
    let incoming = try Properties(template)
    guard !incoming.header.isEmpty else { return (template, selection) }
    let current = try Properties(source)
    let existing = Set(current.fields.map { $0.key.lowercased() })
    var lines = current.rows.map { $0.1 }
    let addingKeys = incoming.fields.contains { !existing.contains($0.key.lowercased()) }
    for (id, row) in incoming.rows where addingKeys || current.header.isEmpty {
      if let id, let field = incoming.original[id], existing.contains(field.key.lowercased()) {
        continue
      }
      lines.append(row.replacingOccurrences(of: incoming.newline, with: current.newline))
    }
    let nl = current.newline
    let header = (["---"] + lines + ["---"]).joined(separator: nl) + nl
    let body = template.dropFirst(incoming.header.count).replacingOccurrences(
      of: incoming.newline, with: nl)
    let start = source.index(source.startIndex, offsetBy: current.header.count)
    if selected.lowerBound < start && !selected.isEmpty {
      throw VaultIssue("Select text below the properties before inserting this template.")
    }
    let from = max(selected.lowerBound, start)
    let end = max(selected.upperBound, start)
    return (header + source[start..<from] + body, NSRange(source.startIndex..<end, in: source))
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
      if old?.kind != field.kind || !(old?.value.utf8.elementsEqual(field.value.utf8) ?? false) {
        if !field.block.isEmpty && !field.isList {
          throw VaultIssue("Change block list types in Source.")
        }
        edited[field.id] =
          try field.block.isEmpty
          ? field.encoded(previous: old) : field.renderBlock(newline, previous: old)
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
                field.isList
                  ? "Comma-separated values"
                  : field.kind == .date
                    ? "YYYY-MM-DD" : field.kind == .dateTime ? "YYYY-MM-DDTHH:mm" : "Value",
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
