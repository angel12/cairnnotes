import SwiftUI

/// A read-only snapshot. Never load plugin code or follow a link to check its target.
struct MigrationReport: Sendable {
  var skipped = [String]()
  var unresolved = [String]()
  var pluginBlocks = [String: [String: Int]]()

  static func inspect(_ index: VaultIndex) async throws -> Self {
    var result = Self()
    for path in index.documents {
      try Task.checkCancellation()
      if index.unavailableForIndexing(path) {
        result.skipped.append(path)
        continue
      }
      var seen = Set<String>()
      for link in index.links[path] ?? [] where seen.insert(link.target).inserted {
        if index.target(link, from: path) == nil {
          result.unresolved.append(path + " → " + link.target)
        }
      }
      guard let body = index.text[path], body.contains("```") || body.contains("~~~") else {
        continue
      }
      let source = body as NSString
      let spans = markdownSpans(source: body)
      // Inline code has a delimiter span at its opening offset, fenced blocks do not.
      let inline = Set(spans.lazy.filter { $0.style == .delimiter }.map(\.start))
      for span in spans where span.style == .code && !inline.contains(span.start) {
        let start = Int(span.start)
        let end = NSMaxRange(source.lineRange(for: NSRange(location: start, length: 0)))
        let opening = source.substring(with: NSRange(location: start, length: end - start))
        guard let marker = opening.first, marker == "`" || marker == "~" else { continue }
        let fence = opening.prefix { $0 == marker }
        guard fence.count >= 3 else { continue }
        let kind = opening.dropFirst(fence.count).trimmingCharacters(in: .whitespacesAndNewlines)
          .lowercased()
        let plugin: String
        switch kind {
        case "dataview", "dataviewjs": plugin = "Dataview"
        case "tasks": plugin = "Tasks"
        case "tracker": plugin = "Tracker"
        case "query", "mermaid":
          let range = NSRange(location: start, length: Int(span.length))
          let lines = source.substring(with: range).split(
            omittingEmptySubsequences: false, whereSeparator: \.isNewline)
          guard lines.count > 1 else { continue }
          let code = lines.dropFirst().dropLast().joined(separator: "\n")
          if kind == "query" {
            guard (try? NoteQuery.parse(code)) == nil else { continue }
            plugin = "Unsupported query"
          } else {
            guard FlowStep.parse(code) == nil else { continue }
            plugin = "Unsupported Mermaid"
          }
        default: continue
        }
        result.pluginBlocks[plugin, default: [:]][path, default: 0] += 1
      }
    }
    return result
  }
}

struct MigrationSection: View {
  let index: VaultIndex
  @State private var report: MigrationReport?

  var body: some View {
    Section {
      if let report {
        rows("Skipped documents", report.skipped)
        rows("Missing or ambiguous targets", report.unresolved)
        pluginRows(report)
      } else {
        ProgressView("Checking links and plugin blocks…")
      }
    } header: {
      Text("Migration review")
    } footer: {
      Text(
        "Checks file targets only. Unsupported query and Mermaid counts are estimates. Dataview, Tasks and Tracker fences suggest plugin use. Cairn keeps their source without running them."
      )
    }
    .task { report = try? await MigrationReport.inspect(index) }
  }

  private func rows(_ title: String, _ items: [String]) -> some View {
    DisclosureGroup("\(title) (\(items.count))") {
      ForEach(items.indices, id: \.self) { i in
        Text(verbatim: items[i]).font(.callout).textSelection(.enabled)
      }
    }.disabled(items.isEmpty)
  }

  private func pluginRows(_ report: MigrationReport) -> some View {
    ForEach(report.pluginBlocks.keys.sorted(), id: \.self) { name in
      let files = report.pluginBlocks[name] ?? [:]
      DisclosureGroup("\(name) blocks (\(files.values.reduce(0, +)))") {
        ForEach(files.keys.sorted(), id: \.self) { path in
          LabeledContent(path, value: String(files[path] ?? 0)).textSelection(.enabled)
        }
      }
    }
  }
}
