// SectionCache.swift — NOLOAD: per-account last-good section snapshots.
//
// Every list section (chat list, teams, To Do, Planner, recordings, transcripts,
// Files, calendar weeks, Shifts weeks) writes its last successful load
// here and paints it on the next launch / account switch before any
// network call, so a pane only shows a loading state on the first-ever
// run with an empty cache. Chat timelines live in MessageHistoryCache
// (HISTLOAD); activity + the apps catalog persist in UserDefaults.
//
// Layout: Application Support/Better Teams/sections[/<accountId>]/
// <key>.json (default account keeps the base dir, like every other
// per-account store). Files are written atomically with
// complete-until-first-auth protection, owner-only permissions. Local
// only — never synced or uploaded. A snapshot that fails to decode
// (model change) is ignored; the section just loads from the network.
import Foundation

/// D10/M16: one serial owner per namespace. Every cache instance for the
/// same directory shares one queue, one generation AND one memory +
/// diskSaved record, so file operations cannot interleave across
/// instances, one instance never serves another's stale bytes, and no
/// instance skips a write another one still owes. Memory-only caches
/// keep a private queue and private state.
final class CacheQueueOwners: @unchecked Sendable {
    static let shared = CacheQueueOwners()
    private let lock = NSLock()
    private var queues: [String: DispatchQueue] = [:]
    private var generations: [String: UInt64] = [:]
    private var sectionStates: [String: SectionCacheState] = [:]
    private var historyStates: [String: HistoryCacheState] = [:]

    /// Serial queue for a namespace. Memory-only caches pass
    /// `transient: true` and get a private queue that is never
    /// registered: one registered queue per memory-only cache leaked
    /// queues without bound (each key is a fresh UUID).
    func queue(key: String, label: String, transient: Bool = false) -> DispatchQueue {
        if transient {
            return DispatchQueue(label: label, qos: .utility)
        }
        lock.lock()
        defer { lock.unlock() }
        if let q = queues[key] { return q }
        let q = DispatchQueue(label: label, qos: .utility)
        queues[key] = q
        return q
    }

    /// Shared memory + diskSaved record for a section namespace.
    func sectionState(key: String) -> SectionCacheState {
        lock.lock()
        defer { lock.unlock() }
        if let s = sectionStates[key] { return s }
        let s = SectionCacheState()
        sectionStates[key] = s
        return s
    }

    /// Shared memory record for a history namespace.
    func historyState(key: String) -> HistoryCacheState {
        lock.lock()
        defer { lock.unlock() }
        if let s = historyStates[key] { return s }
        let s = HistoryCacheState()
        historyStates[key] = s
        return s
    }

    /// Generation captured by a queued write; compared at execution time.
    func currentGeneration(key: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generations[key, default: 0]
    }

    /// Bump the namespace generation (removeAll); queued writes from the
    /// previous generation drop when they execute.
    @discardableResult
    func invalidate(key: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let n = generations[key, default: 0] + 1
        generations[key] = n
        return n
    }
}

/// Shared per-namespace section state: memory, byte accounting and the
/// honest disk record. Lives in the owner so every instance for one
/// directory reads and writes the same versions.
final class SectionCacheState: @unchecked Sendable {
    let lock = NSLock()
    var memory: [String: Data] = [:]
    var memorySizes: [String: Int] = [:]
    var memoryOrder: [String] = []
    var memoryBytes = 0
    /// Last bytes actually persisted to disk per key. Memory equality
    /// alone cannot gate a retry: a failed write must not suppress the
    /// next save.
    var diskSaved: [String: Data] = [:]
}

/// Shared per-namespace history state: memory entries, insertion order
/// and byte accounting. Lives in the owner so every instance for one
/// directory reads and writes the same versions.
final class HistoryCacheState: @unchecked Sendable {
    let lock = NSLock()
    var memory: [String: MessageHistoryCache.Entry] = [:]
    var memoryOrder: [String] = []
    var memoryBytes = 0
    var messageCount = 0
}

public final class SectionCache: @unchecked Sendable {
    /// F4: in-memory cap (~8MB). Past it the largest snapshot goes
    /// first (ties break oldest-first).
    public static let maxMemoryBytes = 8 * 1024 * 1024
    /// F4: on-disk cap for the whole directory (~32MB). Past it the
    /// oldest file goes first.
    public static let maxDiskBytes = 32 * 1024 * 1024

    /// Shared-namespace generation key (path-based for disk caches, unique
    /// per memory-only instance). Bumped by removeAll; queued saves from an
    /// older generation are dropped.
    private let namespaceKey: String
    private let directory: URL?
    private let queue: DispatchQueue
    /// One owner per namespace: memory, byte accounting and the honest
    /// disk record are shared by every instance for one directory, so a
    /// second instance never serves the first one's stale bytes.
    /// Memory-only caches keep a private state (never registered).
    private let state: SectionCacheState

    /// `directory` nil = memory only (tests, demo).
    public init(directory: URL?) {
        self.directory = directory
        if let dir = directory {
            self.namespaceKey = "section:" + dir.path
            self.state = CacheQueueOwners.shared.sectionState(key: namespaceKey)
            self.queue = CacheQueueOwners.shared.queue(
                key: namespaceKey, label: "bt.section-cache")
        } else {
            self.namespaceKey = "section-memory:" + UUID().uuidString
            self.state = SectionCacheState()
            self.queue = CacheQueueOwners.shared.queue(
                key: namespaceKey, label: "bt.section-cache", transient: true)
        }
    }

    public static func memoryOnly() -> SectionCache {
        SectionCache(directory: nil)
    }

    public static func disk(for accountID: String) -> SectionCache {
        SectionCache(directory: directory(for: accountID))
    }

    /// Base dir for per-account section caches. Exposed for removal
    /// containment (msg-b07 B13): the recursive delete must stay under it.
    public static func baseDirectory() -> URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        return appSupport.appendingPathComponent("\(AppIdentity.name)/sections", isDirectory: true)
    }

    public static func directory(for accountID: String) -> URL? {
        guard let base = baseDirectory() else { return nil }
        return AccountProfile.resolvedDir(base, for: accountID)
    }

    /// Snapshot key → file name (keys may carry ids: `shifts.<team>.<week>`).
    public static func fileName(for key: String) -> String {
        MessageHistoryCache.fileName(for: key)
    }

    /// Last saved value for `key` (memory, else disk; synchronous —
    /// snapshots are small JSON lists). Logs the load duration. Memory
    /// hits never touch the queue: a hit served behind queued disk
    /// writes would stall every read on unrelated I/O.
    public func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        let start = DispatchTime.now().uptimeNanoseconds
        // Fast path: memory serves immediately, no queue wait.
        state.lock.lock()
        let hit = state.memory[key]
        state.lock.unlock()
        if let hit {
            guard let value = try? JSONDecoder().decode(type, from: hit) else {
                Log.store.error("snapshot decode failed \(Self.kind(key), privacy: .public)")
                return nil
            }
            Log.store.info("snapshot load \(Self.kind(key), privacy: .public) \(hit.count, privacy: .public)B memory \(Log.ms(since: start), privacy: .public)ms")
            return value
        }
        // Slow path: drain queued saves first, then recheck memory
        // (a save queued before this load wins), then disk.
        queue.sync {}
        state.lock.lock()
        if let data = state.memory[key] {
            state.lock.unlock()
            guard let value = try? JSONDecoder().decode(type, from: data) else {
                Log.store.error("snapshot decode failed \(Self.kind(key), privacy: .public)")
                return nil
            }
            Log.store.info("snapshot load \(Self.kind(key), privacy: .public) \(data.count, privacy: .public)B memory \(Log.ms(since: start), privacy: .public)ms")
            return value
        }
        state.lock.unlock()
        guard let dir = directory else { return nil }
        // The read runs outside the serial owner, so a removeAll that
        // lands mid-read must not repopulate memory with stale bytes:
        // the generation below is rechecked before any insert.
        let gen = CacheQueueOwners.shared.currentGeneration(key: namespaceKey)
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(Self.fileName(for: key))) else { return nil }
        guard let value = try? JSONDecoder().decode(type, from: data) else {
            Log.store.error("snapshot decode failed \(Self.kind(key), privacy: .public)")
            return nil
        }
        state.lock.lock()
        // Stale disk bytes (a clear landed mid-read) are dropped, never
        // cached; a newer memory entry always wins over this read.
        if CacheQueueOwners.shared.currentGeneration(key: namespaceKey) == gen, state.memory[key] == nil {
            insertMemoryLocked(key: key, data: data)
        }
        state.lock.unlock()
        Log.store.info("snapshot load \(Self.kind(key), privacy: .public) \(data.count, privacy: .public)B disk \(Log.ms(since: start), privacy: .public)ms")
        return value
    }

    /// Remember `value` as the last good snapshot for `key`. Encoding
    /// and the disk write run behind on a utility queue (never on the
    /// main thread); bytes already persisted are not rewritten. A queued
    /// save invalidated by a later removeAll is dropped, never refilled.
    public func save<T: Encodable & Sendable>(_ value: T, key: String) {
        let dir = directory
        let kind = Self.kind(key)
        let gen = CacheQueueOwners.shared.currentGeneration(key: namespaceKey)
        queue.async { [self] in
            guard CacheQueueOwners.shared.currentGeneration(key: namespaceKey) == gen
            else { return } // superseded by removeAll
            let start = DispatchTime.now().uptimeNanoseconds
            guard let data = try? JSONEncoder().encode(value) else { return }
            // Re-check after the encode: a removeAll that landed while
            // encoding owns the namespace now — inserting would refill
            // memory right after the reset.
            guard CacheQueueOwners.shared.currentGeneration(key: namespaceKey) == gen
            else { return }
            state.lock.lock()
            // Memory serves reads immediately; the disk gate below is the
            // honest record — a failed write must not suppress a retry.
            let unchanged: Bool
            if dir == nil {
                unchanged = state.memory[key] == data
            } else {
                unchanged = state.diskSaved[key] == data
            }
            insertMemoryLocked(key: key, data: data)
            state.lock.unlock()
            guard !unchanged, let dir else { return }
            let url = dir.appendingPathComponent(Self.fileName(for: key))
            let fm = FileManager.default
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            }
            let wrote: Bool
            do {
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                wrote = true
            } catch {
                // Volumes without data protection reject the class.
                do {
                    try data.write(to: url, options: .atomic)
                    wrote = true
                } catch {
                    wrote = false
                }
            }
            if wrote {
                // F4: a fresh file may push the directory past its cap.
                Self.sweepDiskIfNeeded(in: dir)
            }
            guard wrote else {
                Log.store.error("snapshot save failed \(kind, privacy: .public) \(data.count, privacy: .public)B")
                return
            }
            state.lock.lock()
            // Only the still-current generation records success: a
            // removeAll that landed mid-write owns the namespace now.
            if CacheQueueOwners.shared.currentGeneration(key: namespaceKey) == gen {
                state.diskSaved[key] = data
            }
            state.lock.unlock()
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            Log.store.info("snapshot save \(kind, privacy: .public) \(data.count, privacy: .public)B \(Log.ms(since: start), privacy: .public)ms")
        }
    }

    /// Drop every snapshot (memory + this cache's top-level files). Drains
    /// queued saves first and invalidates them, so completion is awaitable:
    /// when removeAll returns, nothing pending can refill the cache.
    /// Must not be called from within the cache's own queue.
    /// F4: memory accounting (tests).
    func memoryUsage() -> (count: Int, bytes: Int) {
        state.lock.lock()
        defer { state.lock.unlock() }
        return (state.memory.count, state.memoryBytes)
    }

    /// Insert under the state lock; trims past the memory cap.
    private func insertMemoryLocked(key: String, data: Data) {
        if let old = state.memorySizes[key] { state.memoryBytes -= old }
        state.memory[key] = data
        state.memorySizes[key] = data.count
        state.memoryBytes += data.count
        state.memoryOrder.removeAll { $0 == key }
        state.memoryOrder.append(key)
        trimMemoryLocked()
    }

    /// Shed largest snapshots first (oldest wins ties) past the cap.
    private func trimMemoryLocked() {
        while state.memoryBytes > Self.maxMemoryBytes, !state.memory.isEmpty {
            var victim: String?
            var victimSize = -1
            for k in state.memoryOrder {
                let s = state.memorySizes[k] ?? 0
                if s > victimSize { victimSize = s; victim = k }
            }
            guard let v = victim ?? state.memoryOrder.first else { break }
            state.memoryBytes -= state.memorySizes[v] ?? 0
            state.memory.removeValue(forKey: v)
            state.memorySizes.removeValue(forKey: v)
            state.memoryOrder.removeAll { $0 == v }
        }
    }

    /// Oldest-first sweep of one snapshots directory past its byte cap.
    /// Regular `.json` files only (same guard as `removeFiles`). The
    /// history cache reuses this with its own (larger) total.
    static func sweepDiskIfNeeded(in dir: URL, fileManager: FileManager = .default, maxBytes: Int = maxDiskBytes) {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: .skipsHiddenFiles) else { return }
        var rows: [(url: URL, size: Int, mtime: Date)] = []
        var total = 0
        for url in urls where url.pathExtension == "json" {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true
            else { continue }
            let size = vals.fileSize ?? 0
            total += size
            rows.append((url, size, vals.contentModificationDate ?? .distantPast))
        }
        guard total > maxBytes else { return }
        rows.sort {
            if $0.mtime != $1.mtime { return $0.mtime < $1.mtime }
            return $0.url.path < $1.url.path
        }
        for row in rows {
            guard total > maxBytes else { break }
            if (try? fileManager.removeItem(at: row.url)) != nil { total -= row.size }
        }
    }

    public func removeAll() {
        CacheQueueOwners.shared.invalidate(key: namespaceKey)
        state.lock.lock()
        state.memory.removeAll()
        state.memorySizes.removeAll()
        state.memoryOrder.removeAll()
        state.memoryBytes = 0
        state.diskSaved.removeAll()
        state.lock.unlock()
        guard let dir = directory else { return }
        queue.sync { Self.removeFiles(in: dir) }
    }

    /// Wait for queued disk writes (tests).
    public func flush() {
        queue.sync {}
    }

    static func removeFiles(in dir: URL, fileManager: FileManager = .default) {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey],
            options: .skipsHiddenFiles) else { return }
        for url in urls where url.pathExtension == "json" {
            // Regular files only: a sibling account directory whose name
            // ends in `.json` (or a symlink) is never removed.
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            else { continue }
            try? fileManager.removeItem(at: url)
        }
    }

    /// Log-safe key kind: the part before the first `.` (ids dropped).
    static func kind(_ key: String) -> String {
        String(key.split(separator: ".", maxSplits: 1).first ?? "")
    }
}
