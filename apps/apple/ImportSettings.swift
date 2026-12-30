import SwiftUI

struct ImportSettings: Sendable {
  var attachment: String?
  var daily: String?
  var exclusions: [String]?
  var warnings = [String]()

  static func preview(_ root: URL) -> Self {
    var result = Self()
    let directory = root.appending(path: ".obsidian")
    guard FileManager.default.fileExists(atPath: directory.path) else { return result }
    guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
    else {
      result.warnings.append("Cannot import from a linked settings folder.")
      return result
    }
    func read(_ name: String) throws -> [String: Any] {
      let url = directory.appending(path: name)
      guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
      let bytes = try NoteFile(root: root, url: url).read(limit: 262144)
      guard let value = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
        throw NoteError.invalidText
      }
      return value
    }
    do {
      let app = try read("app.json")
      result.attachment = app["attachmentFolderPath"] as? String
      if let paths = app["userIgnoreFilters"] as? [String] {
        let folders = paths.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        result.exclusions = folders.filter(VaultDisk.acceptsPath)
        if result.exclusions?.count != paths.count {
          result.warnings.append(
            "Skipped unsupported exclusions. Only literal vault paths are available.")
        }
      }
    } catch { result.warnings.append("Could not read app.json.") }
    do {
      let settings = try read("daily-notes.json")
      result.daily = settings["folder"] as? String
      if result.daily == "/" { result.daily = "" }
      if let format = settings["format"] as? String, !format.isEmpty, format != "YYYY-MM-DD" {
        result.warnings.append("Daily names remain YYYY-MM-DD. Only the folder can be imported.")
      }
    } catch { result.warnings.append("Could not read daily-notes.json.") }
    return result
  }
}

struct ImportPreview: View {
  let root: URL
  @Binding var settings: CaptureSettings
  @State private var preview: ImportSettings?
  var body: some View {
    Section {
      if let preview {
        if let folder = preview.attachment {
          Button("Use attachment folder · " + folder) { settings.attachment = folder }
        }
        if let daily = preview.daily {
          Button("Use daily folder · " + (daily.isEmpty ? "Vault root" : daily)) {
            settings.dailyFolder = daily
          }
        }
        if let paths = preview.exclusions, !paths.isEmpty {
          DisclosureGroup("Sidebar exclusions (\(paths.count))") {
            ForEach(paths.indices, id: \.self) { Text(verbatim: paths[$0]) }
            Button("Replace sidebar exclusions") {
              settings.exclusions = paths.joined(separator: "\n")
            }
          }
        }
        ForEach(preview.warnings, id: \.self) { Text($0) }
        if preview.attachment == nil && preview.daily == nil && preview.exclusions?.isEmpty != false
        {
          Text("No supported settings found.")
        }
      } else {
        Button("Preview Obsidian settings") {
          Task { preview = await Task.detached { ImportSettings.preview(root) }.value }
        }
      }
    } footer: {
      Text(
        "Choose individual settings, then Save to apply on this device. Cancel discards changes. Obsidian files stay untouched."
      )
    }
  }
}
