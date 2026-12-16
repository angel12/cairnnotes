#if os(iOS)
  import BackgroundTasks
  import UIKit

  @MainActor enum BackgroundSync {
    static let identifier = "com.spencermcguire.cairnnotes.refresh"
    static var warning: String? {
      UserDefaults.standard.string(forKey: "backgroundSyncWarning")
    }

    private static let bookmarkKey = "backgroundVaultBookmarks"
    static func register(_ url: URL, entries: [SavedPair]) throws {
      let defaults = UserDefaults.standard
      var bookmarks = defaults.dictionary(forKey: bookmarkKey) as? [String: Data] ?? [:]
      let id = try SyncIdentity.account(url)
      if entries.contains(where: { $0.live == true }) {
        bookmarks[id] = try url.bookmarkData(
          options: .minimalBookmark,
          includingResourceValuesForKeys: nil, relativeTo: nil)
      } else {
        bookmarks[id] = nil
      }
      defaults.set(bookmarks, forKey: bookmarkKey)
    }

    static func schedule() {
      let defaults = UserDefaults.standard
      let scheduler = BGTaskScheduler.shared
      scheduler.cancel(taskRequestWithIdentifier: identifier)
      defaults.removeObject(forKey: "backgroundSyncWarning")
      guard defaults.bool(forKey: "backgroundSync") else { return }
      let request = BGAppRefreshTaskRequest(identifier: identifier)
      request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
      do { try scheduler.submit(request) } catch {
        defaults.set(
          "Background refresh unavailable. Check Background App Refresh in Settings.",
          forKey: "backgroundSyncWarning")
      }
    }

    static func refresh() async {
      schedule()
      let bookmarks =
        UserDefaults.standard.dictionary(forKey: bookmarkKey) as? [String: Data] ?? [:]
      for (id, data) in bookmarks {
        guard UserDefaults.standard.bool(forKey: "backgroundSync"),
          UIApplication.shared.applicationState == .background, !Task.isCancelled
        else { return }
        var stale = false
        guard
          let url = try? URL(
            resolvingBookmarkData: data, options: .withoutUI,
            relativeTo: nil, bookmarkDataIsStale: &stale)
        else { continue }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard (try? SyncIdentity.account(url)) == id else { continue }
        var warnings: [String] = []
        guard VaultDisk(root: url).drafts(warnings: &warnings).isEmpty, warnings.isEmpty else {
          continue
        }
        let library = Library()
        library.root = url
        await library.watchShares(url, once: true) {
          UIApplication.shared.applicationState == .background
            && UserDefaults.standard.bool(forKey: "backgroundSync")
        }
      }
    }
  }
#endif
