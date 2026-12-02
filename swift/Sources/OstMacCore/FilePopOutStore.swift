// FilePopOutStore.swift — gap-g8: file-preview pop-out registry.
//
// E1-POPOUT contract mirrored for Shared-tab files: one file = max
// one preview window; re-pop focuses (pop returns nil); the preview
// live-updates from the Shared list (rename/move land via
// `refresh`, confirmed deletes via `confirmDeleted`); close loses no
// state (the snapshot stays cached —
// re-pop restores instantly with no refetch).
//
// Keys are composite `chatID + separator + fileID` (drive item ids
// are chat-scoped in the list responses, so the chat disambiguates).
// Snapshots resolve from the live SharedFilesStore at pop time; the
// host pushes list changes through `refresh(chatID:files:)` (a
// `$files` subscription), so a rename in the main window updates the
// popped preview in place. A refresh miss only means "not on this
// page", so confirmed deletions arrive separately through
// `confirmDeleted(keys:)` (a `$confirmedDeletedKeys` subscription).
//
//   let pops = FilePopOutStore()
//   if let v = pops.pop(chatID: id, file: f) { openWindow(value: v) }
//   pops.refresh(chatID: id, files: store.files) // live updates
//   pops.close(key: v.key) // red dot: snapshot stays
import Combine
import Foundation

/// Value-driven window value for one popped file preview. A distinct
/// type (not String) so `openWindow(value:)` routes to the file scene
/// even though the chat + account scenes share `String.self`.
public struct FilePopoutValue: Codable, Hashable, Sendable {
    public let key: String

    public init(key: String) {
        self.key = key
    }
}

/// Cached preview snapshot: the chat it belongs to plus the file row
/// as last seen (live list pushes refresh it in place).
public struct FilePopoutEntry: Equatable, Sendable {
    public let key: String
    public let chatID: String
    public var file: SharedFile
    /// F4: rough row weight (names + URLs), for the registry byte total.
    public var byteSize: Int

    public init(key: String, chatID: String, file: SharedFile) {
        self.key = key
        self.chatID = chatID
        self.file = file
        self.byteSize = Self.estimatedBytes(of: file)
    }

    /// F4: row weight without touching bytes (metadata only, never the
    /// file contents — previews never prefetch).
    public static func estimatedBytes(of file: SharedFile) -> Int {
        file.id.utf8.count + file.name.utf8.count
            + (file.mime?.utf8.count ?? 0)
            + (file.web_url?.utf8.count ?? 0)
            + (file.download_url?.utf8.count ?? 0)
            + (file.sender?.utf8.count ?? 0) + 128
    }
}

/// Popped-file registry + snapshot cache.
@MainActor
public final class FilePopOutStore: ObservableObject {
    /// Currently visible pop-outs (one composite key per window).
    @Published public private(set) var poppedKeys: Set<String> = []
    /// Session snapshot cache (key → entry). Plain (never
    /// @Published): resolved during window-body eval, must not
    /// republish mid-render. Published separately via `revision`
    /// (the preview observes the store, reads the entry by key).
    public private(set) var entries: [String: FilePopoutEntry] = [:]
    /// Insertion order (front = oldest) for the F4 eviction below.
    private var entryOrder: [String] = []
    /// F4: most snapshots kept. Closed keys go first; a visible preview
    /// is never evicted (the cap is soft while every key is popped).
    public static let maxEntries = 20
    /// Bumps on every snapshot refresh so open previews re-render.
    @Published public private(set) var revision = 0

    /// Composite-key separator (ids never contain newlines).
    public nonisolated static let separator = "\n"

    /// Drive-qualified key for one file: `chat\ndrive\nfile` (3 parts).
    /// Files without a drive keep the legacy 2-part `chat\nfile` shape,
    /// so existing keys/tests/fixtures resolve unchanged.
    nonisolated public static func key(chatID: String, file: SharedFile) -> String {
        let chat = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileID = file.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let drive = file.drive_id, !drive.isEmpty else {
            return key(chatID: chat, fileID: fileID)
        }
        return "\(chat)\(separator)\(drive)\(separator)\(fileID)"
    }

    /// Owning account (d1-accounts, A5): cached snapshots were popped
    /// under this account. Composite keys carry no account, so the
    /// whole registry is dropped on switch instead of re-keyed.
    public private(set) var owningAccountID: String?

    public init() {}

    /// d1-accounts (A5): close every window and drop all cached
    /// snapshots. Keys are `chatID + fileID` with no account — keeping
    /// them would show A's files (and refresh them from B's list) in B.
    public func resetForAccount(accountID: String) {
        poppedKeys.removeAll()
        entries.removeAll()
        entryOrder.removeAll()
        owningAccountID = accountID
    }

    /// Composite key for a chat + file pair. Blank chat or file ids
    /// still key (callers fall back to the key as the title).
    nonisolated public static func key(chatID: String, fileID: String) -> String {
        "\(chatID)\(separator)\(fileID)"
    }

    /// Split a composite key back into (chatID, driveID, fileID).
    /// Legacy 2-part keys read the drive as ""; keys without the
    /// separator read as ("", "", key).
    nonisolated public static func split(_ key: String) -> (chatID: String, driveID: String, fileID: String) {
        let parts = key.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        switch parts.count {
        case 0: return ("", "", "")
        case 1: return ("", "", parts[0])
        case 2: return (parts[0], "", parts[1])
        default: return (parts[0], parts[1], parts[2...].joined(separator: "\n"))
        }
    }

    /// Pop a file: the window value when newly popped, nil when already
    /// popped (caller focuses the existing window) or the file id is
    /// blank. Re-pop of a closed key restores the cached snapshot
    /// when the caller passes the same file (no refetch); a changed
    /// row updates the cache.
    public func pop(chatID: String, file: SharedFile) -> FilePopoutValue? {
        let fileID = file.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fileID.isEmpty else { return nil }
        let chat = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        let k = Self.key(chatID: chat, file: file)
        guard !poppedKeys.contains(k) else { return nil }
        if entries[k] == nil || entries[k]?.file != file {
            entries[k] = FilePopoutEntry(key: k, chatID: chat, file: file)
            revision += 1
        }
        entryOrder.removeAll { $0 == k }
        entryOrder.append(k)
        // Track visibility BEFORE evicting: the new key is visible, so
        // the cap only ever takes closed snapshots (never itself).
        poppedKeys.insert(k)
        evictIfNeeded()
        return FilePopoutValue(key: k)
    }

    /// True while the file has a visible pop-out window.
    public func isPopped(key: String) -> Bool {
        poppedKeys.contains(key)
    }

    /// Window closed (red dot): the key leaves the visible set while
    /// its snapshot stays cached for the session — re-pop restores
    /// instantly with no refetch.
    public func close(key: String) {
        poppedKeys.remove(key)
    }

    /// Cached snapshot for a key (nil when never popped — restored
    /// windows for forgotten keys render "no longer available").
    public func entry(for key: String) -> FilePopoutEntry? {
        entries[key]
    }

    /// F4: drop oldest closed snapshots past `maxEntries`. Open previews
    /// keep theirs; `byteSize` is recomputed on every pop/refresh.
    private func evictIfNeeded() {
        while entries.count > Self.maxEntries {
            guard let victim = entryOrder.first(where: { !poppedKeys.contains($0) })
            else { break } // all visible: keep (soft cap)
            entries.removeValue(forKey: victim)
            entryOrder.removeAll { $0 == victim }
        }
    }

    /// F4: snapshot count + summed row weights (tests).
    func usage() -> (count: Int, bytes: Int) {
        (entries.count, entries.values.reduce(0, { $0 + $1.byteSize }))
    }

    /// Live-update fan-in: upsert every cached snapshot whose chat
    /// matches from the latest list. Renames/moves land in place.
    /// Files missing from the list keep their last snapshot: a miss
    /// is only "not on this page" (pagination, another folder), never
    /// proof of deletion — the preview never blanks under a refresh.
    /// True when at least one snapshot changed.
    @discardableResult
    public func refresh(chatID: String, files: [SharedFile]) -> Bool {
        var changed = false
        for (k, e) in entries where e.chatID == chatID {
            guard let fresh = files.first(where: {
                $0.id == e.file.id && $0.drive_id == e.file.drive_id
            }) else { continue }
            if fresh != e.file {
                entries[k] = FilePopoutEntry(key: k, chatID: chatID, file: fresh)
                changed = true
            }
        }
        if changed { revision += 1 }
        return changed
    }

    /// Confirmed-deletion fan-in (the companion to `refresh`): drops
    /// snapshots the store has confirmed deleted (SharedFilesStore
    /// publishes these as composite keys; the host forwards them).
    /// Only these keys drop — a refresh miss never does. The window
    /// key stays popped, so the open preview renders "no longer
    /// available" instead of a stale file. True when anything dropped.
    @discardableResult
    public func confirmDeleted(keys: Set<String>) -> Bool {
        var changed = false
        for k in keys where entries[k] != nil {
            entries.removeValue(forKey: k)
            changed = true
        }
        if changed { revision += 1 }
        return changed
    }
}
