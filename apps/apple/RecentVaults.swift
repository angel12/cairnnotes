import SwiftUI

struct RecentVault: Codable, Identifiable, Equatable {
  let id: String
  let bookmark: Data

  static func path(_ url: URL) -> String {
    url.resolvingSymlinksInPath().standardizedFileURL.path
  }

  var name: String { (id as NSString).lastPathComponent }

  static func make(_ url: URL) throws -> RecentVault {
    #if os(macOS)
      let options: URL.BookmarkCreationOptions = [.withSecurityScope]
    #else
      let options: URL.BookmarkCreationOptions = [.minimalBookmark]
    #endif
    return RecentVault(
      id: RecentVault.path(url),
      bookmark: try url.bookmarkData(options: options, includingResourceValuesForKeys: nil,
        relativeTo: nil))
  }

  func resolve() throws -> URL {
    #if os(macOS)
      let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI, .withoutMounting]
    #else
      let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutImplicitStartAccessing]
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
  private var restored = false
  private var lastSelection: ContinuousClock.Instant?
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

  // WindowGroup creates a Library per window. Restore only the first one.
  func takeLaunchVault() -> RecentVault? {
    guard !restored else { return nil }
    restored = true
    return launchVault
  }

  func useSampleOnLaunch(requested: ContinuousClock.Instant = .now) {
    if let lastSelection, requested < lastSelection { return }
    lastSelection = requested
    defaults.set("", forKey: launchKey)
  }

  func remember(
    _ url: URL, replacing previous: RecentVault? = nil, requested: ContinuousClock.Instant = .now
  ) async throws {
    let entry = try await Task.detached(priority: .userInitiated) { try RecentVault.make(url) }.value
    // A different window may have forgotten this vault while the folder was opening.
    if let previous, !entries.contains(where: { $0.id == previous.id }) { return }
    let others = entries.filter { $0.id != entry.id && $0.id != previous?.id }
    if let lastSelection, requested < lastSelection {
      if !entries.contains(where: { $0.id == entry.id }) { save(others + [entry]) }
      return
    }
    lastSelection = requested
    save([entry] + others)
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

extension Library {
  func restoreVault(from history: RecentVaults) {
    guard root == nil, !locked else { return }
    if let entry = history.takeLaunchVault() {
      reopen(entry, history: history)
    } else {
      open(demo)
    }
  }

  func reopen(_ entry: RecentVault, history: RecentVaults) {
    guard !locked else { return }
    let requested = ContinuousClock.now
    loading = true
    Task {
      // A bookmark can point to a slow network volume or file provider.
      do {
        let url = try await Task.detached(priority: .userInitiated) { try entry.resolve() }.value
        loading = false
        openFolder(url, history: history, replacing: entry, requested: requested)
      } catch {
        loading = false
        reopenFailed(entry, history: history, requested: requested)
        if root == nil { open(demo) }
      }
    }
  }

  private func reopenFailed(
    _ entry: RecentVault, history: RecentVaults, requested: ContinuousClock.Instant
  ) {
    if root == nil { history.useSampleOnLaunch(requested: requested) }
    error = "Could not reopen “" + entry.name
      + "”. Choose Open vault… to locate the folder again."
  }

  func openFolder(
    _ url: URL, history: RecentVaults, replacing entry: RecentVault? = nil,
    requested: ContinuousClock.Instant = .now, showing todo: Todo? = nil
  ) {
    open(url, select: todo?.path, report: entry == nil, onFailure: { [weak self] error in
      if let entry {
        self?.reopenFailed(entry, history: history, requested: requested)
      } else {
        self?.error = error.localizedDescription
      }
    }) { [weak self] in
      if let todo {
        if self?.selection == todo.path {
          self?.markerJump = todo
        } else {
          self?.error = "“" + todo.path + "” is no longer in “" + url.lastPathComponent + "”."
        }
      }
      do { try await history.remember(url, replacing: entry, requested: requested) } catch {
        self?.error = "Opened the vault, but could not remember it. " + error.localizedDescription
      }
    }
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
            Text("Removing a vault leaves its files in place. If you remove the last vault you opened, Cairn will start with the sample vault.")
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
