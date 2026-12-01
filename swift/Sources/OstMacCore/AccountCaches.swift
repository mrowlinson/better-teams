// AccountCaches.swift — d1-accounts: per-account cache removal.
//
// Every per-account store keys off AccountProfile (`.<accountId>`
// UserDefaults suffix / `<accountId>/` disk subdir); the default
// account keeps the legacy keys/dirs. Removal deletes exactly one
// account's namespace — sibling accounts are untouched.
import Foundation

public enum AccountCaches {
    /// All UserDefaults keys in one account's namespace — the single
    /// removal manifest (msg-b07 B13). Every per-account family lives
    /// here, including the UI-owned ones (single-sourced through
    /// `AccountProfile` builders so writers and removal cannot drift)
    /// and the call-history `.hiddenFeed` companion (previously omitted,
    /// so a removed account's hidden-feed rows survived).
    public static func keys(for accountID: String) -> [String] {
        let activityKey = ActivityStore.key(for: accountID)
        return [
            PinnedMessages.key(for: accountID),
            PinnedMessages.key(for: accountID) + ".dismissed",
            UserPinStore.key(for: accountID),
            ReactionRecents.key(for: accountID),
            BlockedStore.key(for: accountID),
            CallHistoryStore.key(for: accountID),
            CallHistoryStore.hiddenKey(for: accountID),
            CallHistoryStore.seenKey(for: accountID),
            FolderStore.foldersKey(for: accountID),
            FolderStore.rulesKey(for: accountID),
            FolderStore.assignmentsKey(for: accountID),
            SavedMessages.key(for: accountID),
            PinnedChannelStore.key(for: accountID),
            activityKey,
            ActivityStore.badgeSeenKey(for: activityKey),
            TeamsAppCatalogCache.key(accountID),
            TeamsAppStoreCache.key(accountID),
            AccountProfile.navKey(for: accountID),
            AccountProfile.webLinksKey(for: accountID),
            AccountProfile.railKey(for: accountID),
            AccountProfile.railCatalogSeededKey(for: accountID),
            AccountProfile.railChannelTabPinsKey(for: accountID),
            AccountProfile.webStoreKey(for: accountID),
            AccountProfile.webStoreSSOMigratedKey(for: accountID),
            AccountProfile.teamsCollapsedKey(for: accountID),
            AccountProfile.chatCollapsedKey(for: accountID),
        ]
    }

    /// Delete one account's caches: its UserDefaults namespace, its
    /// search index, its RichMedia + meetings + history + sections disk
    /// namespaces, and its meeting-settings entry. The default account's
    /// disk cleanup removes top-level files only (sibling subdirs nested
    /// under the legacy dirs survive).
    ///
    /// Every recursive delete is containment-checked against its own
    /// base (msg-b07 B13): a target that is not a proper descendant of
    /// its base is refused and reported, never deleted — a mapping
    /// regression must fail loudly, not wipe a namespace or container.
    /// Failure descriptions carry the label plus the error domain/code
    /// only, never filenames.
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
        let record: (String) -> Void = { desc in
            failures.append(desc)
            Log.store.error("account cache remove failed \(desc, privacy: .public)")
        }
        // Recursive delete with containment (B13): refuse anything that
        // is not a proper descendant of its own base.
        let removeURL: (URL?, URL?, String) -> Void = { url, base, label in
            guard let url, let base else { return }
            let target = url.standardizedFileURL
            let root = base.standardizedFileURL
            guard target.path != root.path, target.path.hasPrefix(root.path + "/") else {
                record("\(label): refused (outside base)")
                return
            }
            guard fileManager.fileExists(atPath: target.path) else { return }
            do {
                try fileManager.removeItem(at: target)
            } catch {
                record("\(label): \(codeOf(error))")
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
                FileManager.default.urls(
                    for: .applicationSupportDirectory, in: .userDomainMask
                ).first,
                "search-index")
        } else {
            let mediaBase = RichMediaCache.defaultDiskDir()
            let meetingsBase = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first.map { MeetingChatStore.meetingsBaseURL(under: $0) }
            removeURL(
                RichMediaCache.diskDir(for: accountID), mediaBase, "rich-media")
            removeURL(
                MeetingChatStore.meetingsDirectory(for: accountID), meetingsBase, "meetings")
            removeURL(
                MessageHistoryCache.directory(for: accountID),
                MessageHistoryCache.baseDirectory(), "history")
            removeURL(
                SectionCache.directory(for: accountID),
                SectionCache.baseDirectory(), "sections")
            removeURL(
                LocalSearchStore.defaultIndexURL(for: accountID),
                FileManager.default.urls(
                    for: .applicationSupportDirectory, in: .userDomainMask
                ).first,
                "search-index")
        }
        MeetingChatSettingsCache.shared.forget(profile: accountID)
        return failures
    }

    /// Error domain + code only (B13): failure reports must never carry
    /// personal filenames — even `Error.localizedDescription` can embed
    /// the offending path.
    static func codeOf(_ error: Error) -> String {
        let e = error as NSError
        return "\(e.domain) code \(e.code)"
    }

    static func removeTopLevelFiles(
        in dir: URL, fileManager: FileManager, failures: inout [String]
    ) {
        let urls: [URL]
        do {
            urls = try fileManager.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isRegularFileKey],
                options: .skipsHiddenFiles)
        } catch {
            failures.append("top-level list: \(codeOf(error))")
            Log.store.error(
                "account cache remove failed top-level list: \(codeOf(error), privacy: .public)")
            return
        }
        for url in urls {
            let regular =
                (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile
                ?? false
            guard regular else { continue }
            do {
                try fileManager.removeItem(at: url)
            } catch {
                failures.append("top-level file: \(codeOf(error))")
                Log.store.error(
                    "account cache remove failed top-level file: \(codeOf(error), privacy: .public)")
            }
        }
    }
}
