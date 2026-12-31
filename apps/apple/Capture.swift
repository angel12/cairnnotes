import Foundation
import SwiftUI

struct CaptureSettings: Equatable, Sendable {
  var dailyFolder = "Daily"
  var templateFolder = "Templates"
  var dailyTemplate = ""
  var attachment = "./"
  var exclusions = ""
  var excludedPaths: [String] { exclusions.split(whereSeparator: \.isNewline).map(String.init) }

  func attachmentPath(_ name: String, beside path: String) throws -> String {
    let parent = (path as NSString).deletingLastPathComponent
    let folder: String
    switch attachment {
    case "/": folder = ""
    case "./": folder = parent
    default:
      let sub = attachment.hasPrefix("./") ? String(attachment.dropFirst(2)) : attachment
      guard VaultDisk.acceptsPath(sub) else { throw NoteError.unsafePath }
      folder = attachment.hasPrefix("./") && !parent.isEmpty ? parent + "/" + sub : sub
    }
    let target = folder.isEmpty ? name : folder + "/" + name
    guard VaultDisk.acceptsPath(target), !name.contains("/"),
      !(attachment == "./" ? name : target).contains(where: { "%#[]|".contains($0) })
    else { throw NoteError.unsafePath }
    return target
  }

  private static func key(_ root: URL) -> String {
    "capture." + VaultDisk(root: root).state.lastPathComponent
  }

  static func load(_ root: URL, defaults: UserDefaults = .standard) -> Self {
    guard let values = defaults.dictionary(forKey: key(root)) as? [String: String] else {
      return Self()
    }
    return Self(
      dailyFolder: values["daily"] ?? "Daily", templateFolder: values["templates"] ?? "Templates",
      dailyTemplate: values["template"] ?? "", attachment: values["attachment"] ?? "./",
      exclusions: values["exclusions"] ?? "")
  }

  func save(_ root: URL, defaults: UserDefaults = .standard) throws {
    let disk = VaultDisk(root: root)
    for folder in [dailyFolder, templateFolder] where !folder.isEmpty {
      _ = try disk.file(folder + "/placeholder.md")
    }
    guard !templateFolder.isEmpty else { throw VaultIssue("Enter a templates folder.") }
    _ = try disk.file(attachmentPath("file.png", beside: "Note.md"))
    guard excludedPaths.allSatisfy(VaultDisk.acceptsPath) else { throw NoteError.unsafePath }
    defaults.set(
      [
        "daily": dailyFolder, "templates": templateFolder, "template": dailyTemplate,
        "attachment": attachment, "exclusions": exclusions,
      ],
      forKey: Self.key(root))
  }

  static func moved(_ moves: [String: String], root: URL) {
    let storageKey = key(root)
    guard var values = UserDefaults.standard.dictionary(forKey: storageKey),
      let path = values["template"] as? String, let destination = moves[path]
    else { return }
    values["template"] = destination
    UserDefaults.standard.set(values, forKey: storageKey)
  }

  func templates(in paths: [String]) -> [String] {
    let prefix = templateFolder + "/"
    return paths.filter { $0.hasPrefix(prefix) }
  }
}

struct NoteStamp: Sendable {
  let day: String
  let time: String

  init(_ date: Date = Date(), zone: TimeZone = .current) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let part = { (unit: Calendar.Component) in calendar.component(unit, from: date) }
    day = String(format: "%04d-%02d-%02d", part(.year), part(.month), part(.day))
    time = String(format: "%02d:%02d", part(.hour), part(.minute))
  }

  func path(in folder: String) -> String {
    (folder.isEmpty ? "" : folder + "/") + day + ".md"
  }

  func render(_ source: String, for path: String) -> String {
    let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    // One pass keeps placeholders in the title literal and leaves unknown syntax intact.
    return source.replacing(#/\{\{(title|date|time)\}\}/#) { match in
      switch match.1 {
      case "title": title
      case "date": day
      default: time
      }
    }
  }
}

extension VaultDisk {
  func createNote(_ path: String, template: String, stamp: NoteStamp, fallback: String = "") throws
  {
    let text: String
    if template.isEmpty {
      text = fallback
    } else {
      guard let source = String(data: try file(template).read(), encoding: .utf8) else {
        throw NoteError.invalidText
      }
      text = stamp.render(source, for: path)
    }
    try installNew(path, data: Data(text.utf8), checkFolderCase: true)
  }

  func dailyNote(_ settings: CaptureSettings, stamp: NoteStamp) throws -> String {
    let path = stamp.path(in: settings.dailyFolder)
    let note = try file(path)
    if !FileManager.default.fileExists(atPath: note.url.path) {
      do {
        try createNote(
          path, template: settings.dailyTemplate, stamp: stamp, fallback: "# " + stamp.day + "\n\n")
      } catch CocoaError.fileWriteFileExists {
        // Another window created today's note first. Read that file below.
      }
    }
    guard String(data: try note.read(), encoding: .utf8) != nil else { throw NoteError.invalidText }
    return path
  }
}

extension Library {
  func openToday() {
    guard !locked, root != nil else { return }
    let stamp = NoteStamp()
    let settings = capture
    let path = stamp.path(in: settings.dailyFolder)
    let matches = index.paths.filter { $0.caseInsensitiveCompare(path) == .orderedSame }
    if matches.contains(path) {
      navigate(path)
    } else if matches.count > 1 {
      error = "Multiple notes match " + path
    } else if let existing = matches.first {
      navigate(existing)
    } else {
      create { disk in try Library.createdNote(disk.dailyNote(settings, stamp: stamp), disk: disk) }
    }
  }
}

struct CaptureSheet: View {
  @ObservedObject var library: Library
  @State var settings: CaptureSettings
  @State private var error: String?
  private var templates: [String] { settings.templates(in: library.index.paths) }

  var body: some View {
    NavigationStack {
      Form {
        if let root = library.root { ImportPreview(root: root, settings: $settings) }
        Section {
          TextField("Attachment location", text: $settings.attachment)
        } header: {
          Text("Markdown attachments")
        } footer: {
          Text(
            "Use ./ beside the note, / at the vault root, ./Media for a subfolder or Media for a vault folder. Attachments must stay within the same sync share."
          )
        }
        Section {
          TextField("One path per line", text: $settings.exclusions, axis: .vertical).lineLimit(
            2...8)
        } header: {
          Text("Sidebar search exclusions")
        } footer: {
          Text(
            "Literal file or folder paths only. Exclusions do not affect syncing or embedded queries."
          )
        }
        Section("Daily notes") {
          TextField("Daily folder", text: $settings.dailyFolder, prompt: Text("Vault root"))
          Text("Today · " + NoteStamp().path(in: settings.dailyFolder)).foregroundStyle(.secondary)
          Picker("Starting template", selection: $settings.dailyTemplate) {
            Text("Date heading").tag("")
            ForEach(templates, id: \.self) { Text($0).tag($0) }
            if !settings.dailyTemplate.isEmpty && !templates.contains(settings.dailyTemplate) {
              let path = settings.dailyTemplate
              Text(library.index.paths.contains(path) ? path : "Missing · " + path).tag(path)
            }
          }
        }
        Section {
          TextField("Templates folder", text: $settings.templateFolder)
            .onChange(of: settings.templateFolder) { _, _ in settings.dailyTemplate = "" }
        } header: {
          Text("Templates")
        } footer: {
          Text(
            "Save a Markdown note in this folder. Use {{title}}, {{date}} and {{time}} for the note name, local date and time."
          )
        }
        if let error { Text(error).foregroundStyle(.red) }
      }
      .formStyle(.grouped)
      .navigationTitle("Capture and attachments")
      .inlineTitleOnMobile()
      .toolbar {
        #if os(iOS)
          // The full name is slightly too wide between Cancel and Save on iPhone.
          ToolbarItem(placement: .principal) {
            Text("Capture and attachments").font(.headline).lineLimit(1).minimumScaleFactor(0.75)
              .accessibilityAddTraits(.isHeader)
          }
        #endif
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { library.action = nil } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            guard let root = library.root else { return }
            do {
              try settings.save(root)
              library.capture = settings
              library.action = nil
            } catch { self.error = error.localizedDescription }
          }
        }
      }
    }
    .frame(minWidth: 310, minHeight: 380)
  }
}
