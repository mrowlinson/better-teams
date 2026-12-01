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

/// D10: one serial owner per on-disk namespace. Every cache instance for the
/// same directory shares one queue, so file operations cannot interleave
/// across instances. Memory-only caches keep a private queue.
final class CacheQueueOwners: @unchecked Sendable {
    static let shared = CacheQueueOwners()
    private let lock = NSLock()
    private var queues: [String: DispatchQueue] = [:]
    private var generations: [String: UInt64] = [:]

    func queue(key: String, label: String) -> DispatchQueue {
        lock.lock()
        defer { lock.unlock() }
        if let q = queues[key] { return q }
        let q = DispatchQueue(label: label, qos: .utility)
        queues[key] = q
        return q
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

public final class SectionCache: @unchecked Sendable {
    /// F4: in-memory cap (~8MB). Past it the largest snapshot goes
    /// first (ties break oldest-first).
    public static let maxMemoryBytes = 8 * 1024 * 1024
    /// F4: on-disk cap for the whole directory (~32MB). Past it the
    /// oldest file goes first.
    public static let maxDiskBytes = 32 * 1024 * 1024

    private let lock = NSLock()
    private var memory: [String: Data] = [:]
    /// F4: per-key bytes + insertion order for the memory trim above.
    private var memorySizes: [String: Int] = [:]
    private var memoryOrder: [String] = []
    private var memoryBytes = 0
    /// Last bytes actually persisted to disk per key. Memory equality alone
    /// cannot gate a retry: a failed write must not suppress the next save.
    private var diskSaved: [String: Data] = [:]
    /// Shared-namespace generation key (path-based for disk caches, unique
    /// per memory-only instance). Bumped by removeAll; queued saves from an
    /// older generation are dropped.
    private let namespaceKey: String
    private let directory: URL?
    private let queue: DispatchQueue

    /// `directory` nil = memory only (tests, demo).
    public init(directory: URL?) {
        self.directory = directory
        if let dir = directory {
            self.namespaceKey = "section:" + dir.path
        } else {
            self.namespaceKey = "section-memory:" + UUID().uuidString
        }
        self.queue = CacheQueueOwners.shared.queue(
            key: namespaceKey, label: "bt.section-cache")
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
    /// snapshots are small JSON lists). Logs the load duration.
    public func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        let start = DispatchTime.now().uptimeNanoseconds
        queue.sync {} // a save still queued lands first
        lock.lock()
        var data = memory[key]
        lock.unlock()
        var source = "memory"
        if data == nil, let dir = directory {
            data = try? Data(contentsOf: dir.appendingPathComponent(Self.fileName(for: key)))
            source = "disk"
            if let data {
                lock.lock()
                insertMemoryLocked(key: key, data: data)
                lock.unlock()
            }
        }
        guard let data else { return nil }
        guard let value = try? JSONDecoder().decode(type, from: data) else {
            Log.store.error("snapshot decode failed \(Self.kind(key), privacy: .public)")
            return nil
        }
        Log.store.info("snapshot load \(Self.kind(key), privacy: .public) \(data.count, privacy: .public)B \(source, privacy: .public) \(Log.ms(since: start), privacy: .public)ms")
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
            lock.lock()
            // Memory serves reads immediately; the disk gate below is the
            // honest record — a failed write must not suppress a retry.
            let unchanged: Bool
            if dir == nil {
                unchanged = memory[key] == data
            } else {
                unchanged = diskSaved[key] == data
            }
            insertMemoryLocked(key: key, data: data)
            lock.unlock()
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
            lock.lock()
            // Only the still-current generation records success: a
            // removeAll that landed mid-write owns the namespace now.
            if CacheQueueOwners.shared.currentGeneration(key: namespaceKey) == gen {
                diskSaved[key] = data
            }
            lock.unlock()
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
        lock.lock()
        defer { lock.unlock() }
        return (memory.count, memoryBytes)
    }

    /// Insert under the caller's lock; trims past the memory cap.
    private func insertMemoryLocked(key: String, data: Data) {
        if let old = memorySizes[key] { memoryBytes -= old }
        memory[key] = data
        memorySizes[key] = data.count
        memoryBytes += data.count
        memoryOrder.removeAll { $0 == key }
        memoryOrder.append(key)
        trimMemoryLocked()
    }

    /// Shed largest snapshots first (oldest wins ties) past the cap.
    private func trimMemoryLocked() {
        while memoryBytes > Self.maxMemoryBytes, !memory.isEmpty {
            var victim: String?
            var victimSize = -1
            for k in memoryOrder {
                let s = memorySizes[k] ?? 0
                if s > victimSize { victimSize = s; victim = k }
            }
            guard let v = victim ?? memoryOrder.first else { break }
            memoryBytes -= memorySizes[v] ?? 0
            memory.removeValue(forKey: v)
            memorySizes.removeValue(forKey: v)
            memoryOrder.removeAll { $0 == v }
        }
    }

    /// Oldest-first sweep of one snapshots directory past its byte cap.
    /// Regular `.json` files only (same guard as `removeFiles`).
    static func sweepDiskIfNeeded(in dir: URL, fileManager: FileManager = .default) {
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
        guard total > maxDiskBytes else { return }
        rows.sort {
            if $0.mtime != $1.mtime { return $0.mtime < $1.mtime }
            return $0.url.path < $1.url.path
        }
        for row in rows {
            guard total > maxDiskBytes else { break }
            if (try? fileManager.removeItem(at: row.url)) != nil { total -= row.size }
        }
    }

    public func removeAll() {
        CacheQueueOwners.shared.invalidate(key: namespaceKey)
        lock.lock()
        memory.removeAll()
        memorySizes.removeAll()
        memoryOrder.removeAll()
        memoryBytes = 0
        diskSaved.removeAll()
        lock.unlock()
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
