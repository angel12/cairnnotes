import Foundation

struct SearchPage: Sendable {
  var paths = [String]()
  var contexts = [String: String]()
  var issue: String?
}

// Parse once per query. Bound both work and recursion for queries embedded in shared notes.
indirect enum NoteQuery {
  case term(String, String)
  case property(String, String)
  case all([Self])
  case any([Self])
  case exclude(Self)

  private static let filters: Set<String> = [
    "file", "path", "content", "tag", "task", "task-todo", "task-done", "links", "linkedby", "is",
  ]

  static func parse(_ input: String, partial: Bool = false) throws -> Self {
    let invalid = VaultIssue(
      "Unsupported search. Check operators, quotes, brackets and parentheses.")
    guard input.utf8.count <= 4096 else { throw VaultIssue("Search exceeds 4,096 bytes.") }
    var tokens = [String]()
    var current = ""
    var quoted = false
    var property = false
    func flush() {
      if !current.isEmpty {
        tokens.append(current)
        current = ""
      }
    }
    for c in input {
      if c == "\"" { quoted.toggle() }
      if !quoted {
        if c == "[" {
          guard !property, current.isEmpty || current == "-" else { throw invalid }
          property = true
        } else if c == "]" {
          guard property else { throw invalid }
          property = false
        } else if !property && (c.isWhitespace || c == "(" || c == ")") {
          flush()
          if !c.isWhitespace { tokens.append(String(c)) }
          continue
        }
      }
      current.append(c)
    }
    flush()
    guard !property, !quoted, tokens.count <= 128 else { throw invalid }
    if tokens.isEmpty { return .all([]) }
    var i = 0
    func group(_ depth: Int) throws -> NoteQuery {
      guard depth <= 12 else { throw invalid }
      var groups = [NoteQuery]()
      var terms = [NoteQuery]()
      while i < tokens.count && tokens[i] != ")" {
        var token = tokens[i]
        i += 1
        if token == "OR", tokens.count > 1 {
          if !partial && terms.isEmpty { throw invalid }
          if !terms.isEmpty {
            groups.append(.all(terms))
            terms = []
          }
          continue
        }
        let negative =
          token.hasPrefix("-") && (token.count > 1 || (i < tokens.count && tokens[i] == "("))
        if negative { token.removeFirst() }
        let item: NoteQuery
        if token == "(" || token.isEmpty {
          if token.isEmpty { i += 1 }
          item = try group(depth + 1)
          guard i < tokens.count, tokens[i] == ")" else { throw invalid }
          i += 1
        } else if token.hasPrefix("[") {
          guard token.hasSuffix("]") else { throw invalid }
          let pair = try token.dropFirst().dropLast().split(
            separator: ":", maxSplits: 1, omittingEmptySubsequences: false
          )
          .map {
            let part = $0.trimmingCharacters(in: .whitespaces)
            if part.count > 1 && part.hasPrefix("/") && part.hasSuffix("/") { throw invalid }
            return part.replacingOccurrences(of: "\"", with: "").trimmingCharacters(
              in: .whitespaces)
          }
          guard let name = pair.first, !name.isEmpty else { throw invalid }
          item = .property(name, pair.count == 2 ? pair[1] : "")
        } else {
          var key = ""
          if !token.hasPrefix("\""), let colon = token.firstIndex(of: ":") {
            key = token[..<colon].lowercased()
            guard filters.contains(key) else { throw invalid }
            token = String(token[token.index(after: colon)...])
          }
          if token.hasPrefix("/") {
            // A bare regex may contain operator text. Within a filter, a new
            // explicit filter starts its own operand (path:/Archive OR path:Trips/).
            if token.dropFirst().hasSuffix("/") { throw invalid }
            for next in tokens[i...] {
              if !key.isEmpty, let colon = next.firstIndex(of: ":"),
                filters.contains(next[..<colon].drop(while: { $0 == "-" }).lowercased())
              {
                break
              }
              if next.hasSuffix("/") { throw invalid }
            }
          }
          let value = token.replacingOccurrences(of: "\"", with: "")
          guard !value.isEmpty, key != "is" || value.lowercased() == "orphan" else { throw invalid }
          item = .term(key, value)
        }
        terms.append(negative ? .exclude(item) : item)
      }
      if !partial && terms.isEmpty { throw invalid }
      if !terms.isEmpty { groups.append(.all(terms)) }
      guard !groups.isEmpty else { throw invalid }
      return .any(groups)
    }
    let result = try group(0)
    guard i == tokens.count else { throw invalid }
    return result
  }

  // nil means no match. Empty text means the path alone explains the match.
  func match(_ term: (String, String) -> String?, property: (String, String) -> String?) -> String?
  {
    switch self {
    case .term(let key, let value): return term(key, value)
    case .property(let name, let value): return property(name, value)
    case .exclude(let child): return child.match(term, property: property) == nil ? "" : nil
    case .all(let terms):
      var context = ""
      for child in terms {
        guard let match = child.match(term, property: property) else { return nil }
        if context.isEmpty { context = match }
      }
      return context
    case .any(let groups):
      for child in groups {
        if let match = child.match(term, property: property) { return match }
      }
      return nil
    }
  }
}

extension String {
  func excerpt(matching term: String) -> String? {
    guard let hit = range(of: term, options: .caseInsensitive, locale: .current) else { return nil }
    let before = self[..<hit.lowerBound].suffix(44).reversed().prefix { !$0.isNewline }.reversed()
    let after = self[hit.lowerBound...].prefix(110).prefix { !$0.isNewline }
    return String(before) + String(after)
  }
}
