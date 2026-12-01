// AccountCaches.swift — d1-accounts: per-account cache removal.
//
// Every per-account store keys off AccountProfile (`.<accountId>`
// UserDefaults suffix / `<accountId>/` disk subdir); the default
// account keeps the legacy keys/dirs. Removal deletes exactly one
// account's namespace — sibling accounts are untouched.
import Foundation

public enum AccountCaches {
    /// All UserDefaults keys in one account's namespace.
    public static func keys(for accountID: String) -> [String] {
        let activityKey = ActivityStore.key(for: accountID)
        return [
            PinnedMessages.key(for: accountID),
            PinnedMessages.key(for: accountID) + ".dismissed",
            UserPinStore.key(for: accountID),
            ReactionRecents.key(for: accountID),
            BlockedStore.key(for: accountID),
            CallHistoryStore.key(for: accountID),
            FolderStore.foldersKey(for: accountID),
            FolderStore.rulesKey(for: accountID),
            FolderStore.assignmentsKey(for: accountID),
            SavedMessages.key(for: accountID),
            PinnedChannelStore.key(for: accountID),
            activityKey,
            ActivityStore.badgeSeenKey(for: activityKey),
            TeamsAppCatalogCache.key(accountID),
            TeamsAppStoreCache.key(accountID),
        ]
    }

    /// Delete one account's caches: its UserDefaults namespace, its
    /// search index, its RichMedia + meetings disk namespaces, and its
    /// meeting-settings entry. The default account's disk cleanup
    /// removes top-level files only (sibling subdirs nested under the
    /// legacy dirs survive).
    ///
    /// Returns one description per item that could not be deleted
    /// (empty = clean). Callers surface non-empty results; every
    /// failure is also logged. UserDefaults removals cannot fail and
    /// are not reported.
    @discardableResult
    public static func remove(
        accountID: String,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> [String] {
        for key in keys(for: accountID) {
            defaults.removeObject(forKey: key)
        }
        var failures: [String] = []
        let removeURL: (URL?, String) -> Void = { url, label in
            guard let url else { return }
            guard fileManager.fileExists(atPath: url.path) else { return }
            do {
                try fileManager.removeItem(at: url)
            } catch {
                let desc = "\(label): \(error)"
                failures.append(desc)
                Log.store.error("account cache remove failed \(desc, privacy: .public)")
            }
        }
        if accountID == AccountProfile.defaultID {
            if let base = RichMediaCache.defaultDiskDir() {
                removeTopLevelFiles(
                    in: base, fileManager: fileManager, failures: &failures)
            }
            if let base = MeetingChatStore.meetingsDirectory() {
                removeTopLevelFiles(
                    in: base, fileManager: fileManager, failures: &failures)
            }
            if let base = MessageHistoryCache.directory(for: accountID) {
                removeTopLevelFiles(
                    in: base, fileManager: fileManager, failures: &failures)
            }
            if let base = SectionCache.directory(for: accountID) {
                removeTopLevelFiles(
                    in: base, fileManager: fileManager, failures: &failures)
            }
            removeURL(
                LocalSearchStore.defaultIndexURL(for: accountID),
                "search-index")
        } else {
            if let dir = RichMediaCache.diskDir(for: accountID) {
                removeURL(dir, "rich-media")
            }
            if let dir = MeetingChatStore.meetingsDirectory(for: accountID) {
                removeURL(dir, "meetings")
            }
            if let dir = MessageHistoryCache.directory(for: accountID) {
                removeURL(dir, "history")
            }
            if let dir = SectionCache.directory(for: accountID) {
                removeURL(dir, "sections")
            }
            removeURL(
                LocalSearchStore.defaultIndexURL(for: accountID),
                "search-index")
        }
        MeetingChatSettingsCache.shared.forget(profile: accountID)
        return failures
    }

    private static func removeTopLevelFiles(
        in dir: URL, fileManager: FileManager, failures: inout [String]
    ) {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey],
            options: .skipsHiddenFiles)
        else { return }
        for url in urls {
            let regular =
                (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile
                ?? false
            guard regular else { continue }
            do {
                try fileManager.removeItem(at: url)
            } catch {
                let desc = "\(url.lastPathComponent): \(error)"
                failures.append(desc)
                Log.store.error("account cache remove failed \(desc, privacy: .public)")
            }
        }
    }
}
