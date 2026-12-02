// MessageHistoryCache.swift — histload: per-chat message snapshot so a
// reopened chat paints instantly (0 network wait) and only the newest
// page is fetched behind it.
//
// One entry per chat: the loaded messages (oldest first) plus the
// opaque older-page cursor that continues right before the oldest
// kept message, so lazy scroll-back resumes where the last visit
// stopped. Memory first, then one JSON file per chat under
// `<appSupport>/<AppIdentity.name>/history[/<accountId>]`. Writes run
// on a serial background queue; reads are synchronous (small files).
import Foundation

public final class MessageHistoryCache: @unchecked Sendable {
    public struct Entry: Codable, Sendable, Equatable {
        public var messages: [ChatMessage]
        /// Cursor for the page right before `messages.first`; nil with
        /// `endOfHistory` = nothing older, nil without = unknown (the
        /// disk copy was trimmed; the next fresh page supplies one).
        public var pageToken: String?
        public var endOfHistory: Bool

        public init(messages: [ChatMessage], pageToken: String?, endOfHistory: Bool) {
            self.messages = messages
            self.pageToken = pageToken
            self.endOfHistory = endOfHistory
        }

        enum CodingKeys: String, CodingKey {
            case v, messages, pageToken, endOfHistory
        }

        /// Legacy disk form (D9): bare wire messages, no version.
        private struct LegacyEntry: Codable {
            var messages: [ChatMessage]
            var pageToken: String?
            var endOfHistory: Bool
        }

        /// Disk form (D9): versioned snapshot messages (host-side flags
        /// preserved), so a cached tombstone/edited/own row reloads with
        /// its semantics. In-memory shape is unchanged.
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(ChatSnapshot.version, forKey: .v)
            try c.encode(messages.map { StoredChatMessage($0) }, forKey: .messages)
            try c.encodeIfPresent(pageToken, forKey: .pageToken)
            try c.encode(endOfHistory, forKey: .endOfHistory)
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if (try c.decodeIfPresent(Int.self, forKey: .v)) == ChatSnapshot.version,
               let stored = try? c.decode([StoredChatMessage].self, forKey: .messages) {
                messages = stored.map(\.message)
            } else {
                messages = try LegacyEntry(from: decoder).messages
            }
            pageToken = try c.decodeIfPresent(String.self, forKey: .pageToken)
            endOfHistory = try c.decodeIfPresent(Bool.self, forKey: .endOfHistory) ?? false
        }
    }

    /// Disk copies keep at most this many newest messages (memory keeps
    /// a smaller window — see `maxMemoryMessages`).
    public static let maxDiskMessages = 2000
    /// F4: memory keeps at most this many newest messages per chat
    /// (independent of the disk window above).
    public static let maxMemoryMessages = 1000
    /// F4: most chats kept in memory (oldest chat evicted first).
    public static let maxMemoryChats = 50
    /// M16: total memory cost bound across ALL chats (not just messages
    /// per file): the oldest chats go first. Per-chat windows alone let
    /// 50 fat chats pin unbounded memory.
    public static let maxMemoryBytesTotal = 32 * 1024 * 1024
    /// M16: total on-disk bound for one account's history directory
    /// (not just messages per file): oldest files go first.
    public static let maxHistoryDiskBytes = 128 * 1024 * 1024
    /// F4: longest `ChatMessage.raw` kept for render mining (mention
    /// tint, attachment refs). Hostile blobs truncate to this prefix;
    /// realistic bubbles are far smaller.
    public static let maxRawBytes = 16 * 1024

    /// Shared-namespace generation key (path-based for disk caches, unique
    /// per memory-only instance). Bumped by removeAll; queued disk writes
    /// from an older generation drop.
    private let namespaceKey: String
    private let directory: URL?
    private let queue: DispatchQueue
    /// One owner per namespace: memory, order and byte accounting are
    /// shared by every instance for one directory. Memory-only caches
    /// keep a private state (never registered).
    private let state: HistoryCacheState

    /// `directory` nil = memory only (tests, pop-outs).
    public init(directory: URL?) {
        self.directory = directory
        if let dir = directory {
            self.namespaceKey = "history:" + dir.path
            self.state = CacheQueueOwners.shared.historyState(key: namespaceKey)
            self.queue = CacheQueueOwners.shared.queue(
                key: namespaceKey, label: "bt.history-cache")
        } else {
            self.namespaceKey = "history-memory:" + UUID().uuidString
            self.state = HistoryCacheState()
            self.queue = CacheQueueOwners.shared.queue(
                key: namespaceKey, label: "bt.history-cache", transient: true)
        }
    }

    public static func memoryOnly() -> MessageHistoryCache {
        MessageHistoryCache(directory: nil)
    }

    /// Per-account disk cache (default account keeps the base dir).
    public static func disk(for accountID: String) -> MessageHistoryCache {
        MessageHistoryCache(directory: directory(for: accountID))
    }

    /// Base dir for per-account history caches. Exposed for removal
    /// containment (msg-b07 B13): the recursive delete must stay under it.
    public static func baseDirectory() -> URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        return appSupport.appendingPathComponent("\(AppIdentity.name)/history", isDirectory: true)
    }

    public static func directory(for accountID: String) -> URL? {
        guard let base = baseDirectory() else { return nil }
        return AccountProfile.resolvedDir(base, for: accountID)
    }

    /// Chat id → stable, collision-safe file name (readable prefix +
    /// FNV-1a 64 of the full id; Swift's `Hasher` is per-process seeded).
    public static func fileName(for chatID: String) -> String {
        let safe = chatID.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) ? String($0) : "_"
        }.joined()
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in chatID.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return String(safe.prefix(80)) + "-" + String(h, radix: 16) + ".json"
    }

    /// Cached entry for a chat: memory, else disk (synchronous). Memory
    /// hits never touch the queue; misses drain queued writes/removals
    /// first, prefer a newer memory entry over the disk bytes when one
    /// landed mid-read, and never install stale disk bytes after a
    /// clear — never stale disk.
    public func load(chatID: String) -> Entry? {
        // Fast path: memory serves immediately, no queue wait.
        state.lock.lock()
        if let e = state.memory[chatID] {
            touchMemoryLocked(chatID: chatID)
            state.lock.unlock()
            return e
        }
        state.lock.unlock()
        // Slow path: queued stores/removals land before the disk read.
        queue.sync {}
        state.lock.lock()
        if let e = state.memory[chatID] {
            touchMemoryLocked(chatID: chatID)
            state.lock.unlock()
            return e
        }
        state.lock.unlock()
        guard let dir = directory else { return nil }
        // The read runs outside the serial owner: capture the
        // generation and drop the bytes if a clear lands mid-read.
        let gen = CacheQueueOwners.shared.currentGeneration(key: namespaceKey)
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(Self.fileName(for: chatID))),
              let e = try? JSONDecoder().decode(Entry.self, from: data),
              !e.messages.isEmpty
        else { return nil }
        state.lock.lock()
        // Memory always wins; disk only fills an empty slot of the
        // still-current generation — a newer install or a clear beats
        // these bytes.
        if let current = state.memory[chatID] {
            touchMemoryLocked(chatID: chatID)
            state.lock.unlock()
            return current
        }
        guard CacheQueueOwners.shared.currentGeneration(key: namespaceKey) == gen else {
            state.lock.unlock()
            return nil
        }
        // F4: disk holds the wide window; memory keeps its own.
        let windowed = Self.diskEntry(e, cap: Self.maxMemoryMessages)
        state.memory[chatID] = windowed
        state.memoryBytes += Self.estimateBytes(windowed.messages)
        state.messageCount += windowed.messages.count
        touchMemoryLocked(chatID: chatID)
        trimMemoryLocked(except: chatID)
        state.lock.unlock()
        return windowed
    }

    /// Remember a chat's loaded list + older-page cursor. Memory updates
    /// now; the disk copy (trimmed to `maxDiskMessages`) writes behind.
    /// An empty snapshot clears the chat instead of leaving the old
    /// snapshot recoverable.
    public func store(chatID: String, messages: [ChatMessage], pageToken: String?) {
        if messages.isEmpty {
            clear(chatID: chatID)
            return
        }
        let entry = Entry(
            messages: Self.truncateRaw(messages), pageToken: pageToken,
            endOfHistory: pageToken == nil)
        state.lock.lock()
        // F4: memory keeps its own smaller window; the disk copy keeps
        // the full `maxDiskMessages` window. Trimming either end drops
        // the cursor (it points before the trimmed-away oldest rows).
        let windowed = Self.diskEntry(entry, cap: Self.maxMemoryMessages)
        if let old = state.memory[chatID] {
            state.memoryBytes -= Self.estimateBytes(old.messages)
            state.messageCount -= old.messages.count
        }
        state.memory[chatID] = windowed
        state.memoryBytes += Self.estimateBytes(windowed.messages)
        state.messageCount += windowed.messages.count
        touchMemoryLocked(chatID: chatID)
        trimMemoryLocked(except: chatID)
        state.lock.unlock()
        let gen = CacheQueueOwners.shared.currentGeneration(key: namespaceKey)
        guard let dir = directory else { return }
        let disk = Self.diskEntry(entry)
        let url = dir.appendingPathComponent(Self.fileName(for: chatID))
        queue.async { [self] in
            guard CacheQueueOwners.shared.currentGeneration(key: namespaceKey) == gen
            else { return } // superseded by removeAll
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard let data = try? JSONEncoder().encode(disk) else { return }
            try? data.write(to: url, options: .atomic)
            // M16: a fresh file may push the account history past its
            // total — oldest files go first.
            SectionCache.sweepDiskIfNeeded(in: dir, maxBytes: Self.maxHistoryDiskBytes)
        }
    }

    /// Cheap cost proxy for one chat's memory window (no re-encode):
    /// per-message overhead plus every payload string kept.
    static func estimateBytes(_ messages: [ChatMessage]) -> Int {
        messages.reduce(0) { acc, m in
            acc + 256 + m.id.utf8.count + m.sender.utf8.count
                + m.timestamp.utf8.count + m.content.utf8.count
                + (m.raw?.utf8.count ?? 0) + (m.reply_to?.utf8.count ?? 0)
                + (m.clientMessageID?.utf8.count ?? 0)
        }
    }

    /// F4: truncate hostile `raw` HTML to a render-sufficient prefix.
    /// Mining (mentions, attachment refs) only reads the head of a
    /// bubble; the cap keeps one giant paste from pinning megabytes.
    public static func truncateRaw(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.map { m in
            guard let raw = m.raw, raw.utf8.count > maxRawBytes else { return m }
            var t = m
            t.raw = String(raw.prefix(maxRawBytes))
            return t
        }
    }

    /// Move a chat to the young end (call with the state lock held).
    private func touchMemoryLocked(chatID: String) {
        state.memoryOrder.removeAll { $0 == chatID }
        state.memoryOrder.append(chatID)
    }

    /// Evict oldest chats past the memory chat cap AND the total byte
    /// cap (call with the state lock held). The chat just
    /// written/loaded is never the victim.
    private func trimMemoryLocked(except current: String) {
        while state.memory.count > Self.maxMemoryChats
            || state.memoryBytes > Self.maxMemoryBytesTotal {
            guard let victim = state.memoryOrder.first(where: { $0 != current })
                ?? state.memoryOrder.first
            else { break }
            if let old = state.memory.removeValue(forKey: victim) {
                state.memoryBytes -= Self.estimateBytes(old.messages)
                state.messageCount -= old.messages.count
            }
            state.memoryOrder.removeAll { $0 == victim }
            // The current chat alone over the byte cap still leaves
            // every older chat evicted; stop rather than evict it.
            if state.memory.count == 1, state.memory[current] != nil { break }
        }
    }

    /// F4: memory chat count (tests).
    func memoryChatCount() -> Int {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.memory.count
    }

    /// M16: memory totals (tests pin the total-cost bound).
    func memoryTotals() -> (chats: Int, bytes: Int, messages: Int) {
        state.lock.lock()
        defer { state.lock.unlock() }
        return (state.memory.count, state.memoryBytes, state.messageCount)
    }

    /// Forget one chat now (memory) and delete its file behind (disk).
    private func clear(chatID: String) {
        state.lock.lock()
        if let old = state.memory.removeValue(forKey: chatID) {
            state.memoryBytes -= Self.estimateBytes(old.messages)
            state.messageCount -= old.messages.count
        }
        state.memoryOrder.removeAll { $0 == chatID }
        state.lock.unlock()
        let gen = CacheQueueOwners.shared.currentGeneration(key: namespaceKey)
        guard let dir = directory else { return }
        let url = dir.appendingPathComponent(Self.fileName(for: chatID))
        queue.async { [self] in
            guard CacheQueueOwners.shared.currentGeneration(key: namespaceKey) == gen
            else { return } // removeAll already owns this
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Disk form: over the cap keeps the newest messages and drops the
    /// cursor (it points before the trimmed-away oldest rows).
    public static func diskEntry(_ e: Entry, cap: Int = maxDiskMessages) -> Entry {
        let cap = max(0, cap)
        guard e.messages.count > cap else { return e }
        return Entry(messages: Array(e.messages.suffix(cap)), pageToken: nil, endOfHistory: false)
    }

    /// Drop every entry (memory + this cache's top-level files; sibling
    /// account subdirs nested under the default dir survive). Drains queued
    /// writes first and invalidates them, so completion is awaitable: when
    /// removeAll returns, nothing pending can refill the cache.
    /// Must not be called from within the cache's own queue.
    public func removeAll() {
        CacheQueueOwners.shared.invalidate(key: namespaceKey)
        state.lock.lock()
        state.memory.removeAll()
        state.memoryOrder.removeAll()
        state.memoryBytes = 0
        state.messageCount = 0
        state.lock.unlock()
        guard let dir = directory else { return }
        queue.sync {
            Self.removeFiles(in: dir)
        }
    }

    public static func removeFiles(in dir: URL, fileManager: FileManager = .default) {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey],
            options: .skipsHiddenFiles)
        else { return }
        for url in urls where url.pathExtension == "json" {
            // Regular files only: a sibling account directory whose name
            // ends in `.json` (or a symlink) is never removed.
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            else { continue }
            try? fileManager.removeItem(at: url)
        }
    }

    /// Wait for queued disk writes (tests).
    func flush() {
        queue.sync {}
    }
}
