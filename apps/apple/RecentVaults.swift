import SwiftUI

struct RecentVault: Codable, Identifiable {
  let id: String
  let bookmark: Data

  var name: String { (id as NSString).lastPathComponent }

  func resolve() throws -> URL {
    #if os(macOS)
      let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
    #else
      let options: URL.BookmarkResolutionOptions = [.withoutUI]
    #endif
    // Every successful reopen replaces the bookmark, including stale ones.
    var stale = false
    return try URL(
      resolvingBookmarkData: bookmark, options: options, relativeTo: nil,
      bookmarkDataIsStale: &stale)
  }
}

@MainActor final class RecentVaults: ObservableObject {
  static let shared = RecentVaults()
  private let defaults: UserDefaults
  private let key = "cairn.recentVaults"
  private let launchKey = "cairn.lastVault"
  @Published private(set) var entries: [RecentVault]

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    entries = defaults.data(forKey: key).flatMap {
      try? PropertyListDecoder().decode([RecentVault].self, from: $0)
    } ?? []
  }

  var launchVault: RecentVault? {
    guard let path = defaults.string(forKey: launchKey) else { return entries.first }
    return entries.first { $0.id == path }
  }

  func useSampleOnLaunch() {
    defaults.set("", forKey: launchKey)
  }

  func remember(_ url: URL, replacing previous: RecentVault? = nil) throws {
    #if os(macOS)
      let options: URL.BookmarkCreationOptions = [.withSecurityScope]
    #else
      let options: URL.BookmarkCreationOptions = [.minimalBookmark]
    #endif
    let entry = RecentVault(
      id: url.standardizedFileURL.path,
      bookmark: try url.bookmarkData(options: options, includingResourceValuesForKeys: nil,
        relativeTo: nil))
    save([entry] + entries.filter { $0.id != entry.id && $0.id != previous?.id })
    defaults.set(entry.id, forKey: launchKey)
  }

  func remove(_ entry: RecentVault) {
    if launchVault?.id == entry.id { useSampleOnLaunch() }
    save(entries.filter { $0.id != entry.id })
  }

  private func save(_ updated: [RecentVault]) {
    defaults.set(try? PropertyListEncoder().encode(updated), forKey: key)
    entries = updated
  }

  func title(for entry: RecentVault) -> String {
    entries.contains { $0.id != entry.id && $0.name == entry.name } ? entry.id : entry.name
  }
}

struct ManageVaults: View {
  @ObservedObject var history: RecentVaults
  let current: String?
  let open: (RecentVault) -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List {
        Section {
          ForEach(history.entries) { entry in
            HStack {
              Button {
                dismiss()
                open(entry)
              } label: {
                HStack {
                  Image(systemName: current == entry.id ? "checkmark" : "folder")
                  VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name).font(.headline)
                    Text(entry.id).font(.caption).foregroundStyle(.secondary)
                      .lineLimit(2).truncationMode(.middle)
                  }
                  Spacer()
                }.contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .disabled(current == entry.id)
              Button("Remove") { history.remove(entry) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(entry.name) from list")
            }.padding(.vertical, 4)
          }
        } footer: {
          if !history.entries.isEmpty {
            Text("Removing a vault only removes it from this list. Its files stay in place.")
          }
        }
      }
      .overlay {
        if history.entries.isEmpty {
          ContentUnavailableView("No recent vaults", systemImage: "folder",
            description: Text("Folders you open as vaults will appear here."))
        }
      }
      .navigationTitle("Manage vaults")
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
    #if os(macOS)
      .frame(minWidth: 480, idealWidth: 540, minHeight: 320, idealHeight: 400)
    #endif
  }
}
