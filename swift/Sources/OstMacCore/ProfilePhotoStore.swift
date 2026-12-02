// ProfilePhotoStore.swift — real profile photos for avatars (Graph
// GET /users/{id}/photo/$value). Disk cache with ETag revalidation and
// max-age, a 404 "no photo" marker, utility-QoS fetches, in-flight
// dedupe and a LIFO queue (the rows that just scrolled on screen go
// first). One observable slot per person so a photo landing redraws
// only that avatar, and a cached photo is there on first render.
import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One person's photo (nil = show initials).
@MainActor
public final class PhotoSlot: ObservableObject {
    @Published public private(set) var image: NSImage?
    nonisolated init() {}
    func set(_ image: NSImage?) { if self.image !== image { self.image = image } }
}

/// What a photo GET returned.
public struct PhotoFetchResult: Sendable {
    public let status: Int
    public let data: Data
    public let etag: String?
    public let maxAge: TimeInterval?

    public init(status: Int, data: Data = Data(), etag: String? = nil, maxAge: TimeInterval? = nil) {
        self.status = status; self.data = data; self.etag = etag; self.maxAge = maxAge
    }
}

@MainActor
public final class ProfilePhotoStore {
    /// GET the photo for a Graph user key, revalidating with `etag`.
    public typealias Fetcher = @Sendable (_ userKey: String, _ etag: String?) throws -> PhotoFetchResult

    struct Meta: Codable, Equatable {
        var etag: String?
        var fetchedAt: Date
        var maxAge: TimeInterval
        /// True when the user has no photo (404) — initials, no refetch until stale.
        var none: Bool
    }

    /// Max concurrent fetches (600-row lists stay gentle on Graph).
    public var maxConcurrent = 4
    /// Freshness when the server sends no max-age.
    public var defaultMaxAge: TimeInterval = 24 * 3600
    public var noneMaxAge: TimeInterval = 6 * 3600
    /// Retained slots/metas/images (insertion order; the oldest idle
    /// key goes past the cap). Tests shrink this to pin the bound.
    public static var maxSlots = 1000
    /// Queued (not yet running) fetches; rows re-request on appear,
    /// so dropping the oldest queued key is safe.
    public static var maxPending = 512
    public var now: () -> Date = { Date() }
    /// Pixel edge photos are stored at (largest avatar is 96 pt @2x).
    nonisolated static let pixelSize = 256

    public let directory: ContactDirectory
    private let fetcher: Fetcher
    private var cacheDir: URL?
    /// S2: disk writes stamped with the owning account. A reset (switch)
    /// bumps this; inflight fetches from the old account land after the
    /// bump and are dropped instead of stored under the new account.
    private var accountGeneration = 0
    private var slots: [String: PhotoSlot] = [:]
    private var metas: [String: Meta] = [:]
    /// LIFO: last requested = first fetched.
    private var pending: [String] = []
    private var running: Set<String> = []
    /// Name-only requests waiting on a directory resolve.
    private var resolving: Set<String> = []
    /// Insertion order for the slot bound (eviction skips live keys).
    private var slotOrder: [String] = []
    /// Id-keys with a disk read in flight (no meta yet; fetch
    /// decisions wait on the backing instead of hitting net).
    private var diskLoading: Set<String> = []
    /// Keys whose fetch decision waits on the disk read above.
    private var wanted: Set<String> = []
    /// Keys known to have image bytes on disk (no stat calls on the
    /// fetch path; maintained by store/remove/disk-load).
    private var diskKnown: Set<String> = []
    /// Fetch count (tests pin dedupe/rate).
    public private(set) var fetchCount = 0

    /// `cacheDir` nil = memory only (demo, tests that don't need disk).
    public nonisolated init(directory: ContactDirectory, cacheDir: URL?, fetcher: @escaping Fetcher) {
        self.directory = directory
        self.cacheDir = cacheDir
        self.fetcher = fetcher
        if let cacheDir {
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        }
    }

    /// Live store: ~/Library/Caches/<bundle>/ProfilePhotos/<account>,
    /// Graph fetcher. The per-account subfolder keeps one account's
    /// avatars (and 404 markers) from ever rendering for another.
    public nonisolated static func live(
        directory: ContactDirectory, profile: String
    ) -> ProfilePhotoStore {
        let dir = profileCacheDir(profile: profile)
        return ProfilePhotoStore(
            directory: directory, cacheDir: dir,
            fetcher: GraphPhotoFetcher.fetch)
    }

    /// Live store for the active profile.
    public nonisolated static func live(directory: ContactDirectory) -> ProfilePhotoStore {
        live(directory: directory, profile: CoreLocal.activeProfileID())
    }

    /// Account-scoped on-disk photo cache (same computation `live`
    /// stores into; removal uses it too).
    public nonisolated static func profileCacheDir(profile: String) -> URL? {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let bundle = Bundle.main.bundleIdentifier ?? "BetterTeams"
        return profileCacheDir(
            profile: profile,
            base: caches.appendingPathComponent(bundle)
                .appendingPathComponent("ProfilePhotos"))
    }

    /// Same computation over an injected base dir (test seam; production
    /// passes the real caches folder above).
    nonisolated static func profileCacheDir(profile: String, base: URL) -> URL {
        let dir = base.appendingPathComponent(safeProfileDir(profile))
        migrateLegacyCacheDir(newDir: dir, profile: profile)
        return dir
    }

    /// Filesystem-safe per-profile folder name (stable per profile,
    /// never empty, never a path). Canonical opaque id: the old
    /// lowercase/truncate/collapse mapping was many-to-one ("Alice" vs
    /// "alice" shared a folder, long ids collided at 64 chars, and
    /// ".." folded onto the "default" folder). The digest suffix keeps
    /// every id distinct and reserved-safe (same scheme as
    /// `AccountProfile.sanitized`).
    nonisolated static func safeProfileDir(_ profile: String) -> String {
        AccountProfile.sanitized(TomlConfig.normalize(profile))
    }

    /// Pre-digest folder mapping (punctuation-collapse, 64-cap).
    /// Read-only: resolves the legacy dir for the one-time migration;
    /// never written.
    nonisolated static func legacySafeProfileDir(_ profile: String) -> String {
        let norm = TomlConfig.normalize(profile)
        var out = ""
        out.reserveCapacity(norm.count)
        for scalar in norm.lowercased().unicodeScalars {
            out.append(CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-")
        }
        while out.contains("--") { out = out.replacingOccurrences(of: "--", with: "-") }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if out.isEmpty { out = "default" }
        return String(out.prefix(64))
    }

    /// One-time legacy mapping migration: move the legacy dir onto the
    /// canonical dir when the canonical dir is absent and the legacy
    /// one exists. Merge-free: a move, never a copy; no-op for fresh
    /// installs and after the first run.
    nonisolated private static func migrateLegacyCacheDir(newDir: URL, profile: String) {
        let legacy = newDir.deletingLastPathComponent()
            .appendingPathComponent(legacySafeProfileDir(profile))
        guard legacy != newDir,
              !FileManager.default.fileExists(atPath: newDir.path),
              FileManager.default.fileExists(atPath: legacy.path)
        else { return }
        try? FileManager.default.moveItem(at: legacy, to: newDir)
    }

    /// Delete one account's on-disk photo cache (account removal).
    /// Missing folder = success (nil). Removes the legacy folder too,
    /// so an unmigrated account's avatars are never left behind.
    @discardableResult
    public nonisolated static func removeCache(profile: String) -> Bool {
        guard let dir = profileCacheDir(profile: profile) else { return true }
        var ok = true
        if FileManager.default.fileExists(atPath: dir.path) {
            ok = (try? FileManager.default.removeItem(at: dir)) != nil
        }
        let legacy = dir.deletingLastPathComponent()
            .appendingPathComponent(legacySafeProfileDir(profile))
        if legacy != dir, FileManager.default.fileExists(atPath: legacy.path) {
            ok = ((try? FileManager.default.removeItem(at: legacy)) != nil) && ok
        }
        return ok
    }

    /// Re-point at a new account (switch): new cache folder, memory and
    /// in-flight results from the old account dropped. Config and the
    /// fetch counter persist (Diagnostics).
    public func resetForAccount(profile: String) {
        accountGeneration += 1
        cacheDir = Self.profileCacheDir(profile: profile)
        if let cacheDir {
            try? FileManager.default.createDirectory(
                at: cacheDir, withIntermediateDirectories: true)
        }
        slots.removeAll()
        metas.removeAll()
        memory.removeAll()
        pending.removeAll()
        resolving.removeAll()
        aliases.removeAll()
        slotOrder.removeAll()
        diskLoading.removeAll()
        wanted.removeAll()
        diskKnown.removeAll()
    }

    /// Demo store: generated abstract images for the canned people.
    public nonisolated static func demo(directory: ContactDirectory) -> ProfilePhotoStore {
        ProfilePhotoStore(directory: directory, cacheDir: nil) { key, _ in
            guard let png = DemoPhotos.png(for: key) else { return PhotoFetchResult(status: 404) }
            return PhotoFetchResult(status: 200, data: png, etag: "demo", maxAge: 365 * 24 * 3600)
        }
    }

    // MARK: slots

    /// The slot for a person, pre-filled from memory so a cached
    /// photo shows on first render (no initials flash). Disk fills in
    /// behind (off-main); the slot updates when it lands.
    public func slot(for ref: ContactRef) -> PhotoSlot {
        let key = cacheKey(for: ref)
        if let s = slots[key] { return s }
        let s = PhotoSlot()
        slots[key] = s
        slotOrder.append(key)
        enforceBounds(except: key)
        if let img = memory[key] {
            s.set(img)
        } else if key.hasPrefix("id:"), metas[key] == nil {
            _ = startDiskLoad(key)
        }
        return s
    }

    /// Ask for a photo (row appeared). Fresh cache = no network.
    public func request(_ ref: ContactRef) {
        let r = directory.enrich(ref)
        guard let userKey = r.graphKey else {
            resolveThenRequest(r)
            return
        }
        let key = "id:" + userKey.lowercased()
        _ = slot(for: r)
        requestKey(key)
    }

    /// Shared fetch decision for one id-key (row appears + disk-load
    /// wakeups re-enter here). Fresh metadata suppresses the fetch
    /// only when it settles the slot: a 404 marker, or a usable image
    /// to revalidate. Fresh metadata with missing bytes refetches.
    private func requestKey(_ key: String) {
        if running.contains(key) { return }
        if let m = metas[key] {
            if now().timeIntervalSince(m.fetchedAt) < m.maxAge {
                if m.none || hasUsableImage(key) { return }
            }
        } else {
            // No meta yet: the disk backing may settle this without
            // the network. Wait for that read (it re-drives this
            // decision) instead of firing a redundant fetch.
            if diskLoading.contains(key) { wanted.insert(key); return }
            if startDiskLoad(key) { wanted.insert(key); return }
        }
        enqueue(key)
    }

    private func enqueue(_ key: String) {
        pending.removeAll { $0 == key }
        pending.append(key)
        while pending.count > Self.maxPending { pending.removeFirst() }
        pump()
    }

    /// True when the slot can show (or revalidate) a photo: memory,
    /// or bytes known on disk. Gates validators: without an image a
    /// 304 would keep the slot empty, so the server must send bytes.
    private func hasUsableImage(_ key: String) -> Bool {
        memory[key] != nil || diskKnown.contains(key)
    }

    /// Row left the screen before its turn: drop it from the queue.
    public func cancel(_ ref: ContactRef) {
        let key = cacheKey(for: ref)
        pending.removeAll { $0 == key }
    }

    private func cacheKey(for ref: ContactRef) -> String {
        let r = directory.enrich(ref)
        return r.graphKey.map { "id:" + $0.lowercased() } ?? "name:" + ContactDirectory.norm(r.name)
    }

    private func resolveThenRequest(_ ref: ContactRef) {
        let nameKey = "name:" + ContactDirectory.norm(ref.name)
        guard !ref.name.isEmpty, !resolving.contains(nameKey) else { return }
        resolving.insert(nameKey)
        Task { [weak self] in
            guard let self else { return }
            let found = await self.directory.resolve(name: ref.name)
            self.resolving.remove(nameKey)
            guard let found, found.graphKey != nil else { return }
            // Point the name slot at the id slot's photo once it lands.
            let idSlot = self.slot(for: found)
            if let nameSlot = self.slots[nameKey], nameSlot !== idSlot {
                nameSlot.set(idSlot.image)
                if !(self.aliases[found.key] ?? []).contains(where: { $0 === nameSlot }) {
                    self.aliases[found.key, default: []].append(nameSlot)
                }
            }
            self.request(found)
        }
    }

    /// Name slots created before the id was known, fed alongside the id slot.
    private var aliases: [String: [PhotoSlot]] = [:]

    // MARK: queue

    private func pump() {
        while running.count < maxConcurrent, let key = pending.popLast() {
            running.insert(key)
            fetchCount += 1
            let userKey = String(key.dropFirst(3))
            // Validators only revalidate a usable image: without one
            // the server must send bytes (a 304 keeps the slot empty).
            let etag: String? = {
                guard hasUsableImage(key), let m = metas[key], !m.none else { return nil }
                return m.etag
            }()
            let fetcher = self.fetcher
            let gen = accountGeneration
            Task { [weak self] in
                let outcome = await Task.blocking(priority: .utility) { () -> (PhotoFetchResult?, Data?) in
                    guard let r = try? fetcher(userKey, etag) else { return (nil, nil) }
                    let small = r.status == 200 ? Self.downscale(r.data) : nil
                    return (r, small)
                }.value
                self?.complete(key: key, result: outcome.0, image: outcome.1, generation: gen)
            }
        }
    }

    private func complete(key: String, result: PhotoFetchResult?, image data: Data?, generation: Int) {
        running.remove(key)
        defer { pump() }
        // S2: landed after an account reset — dropped, never stored
        // under the new account.
        guard generation == accountGeneration else { return }
        guard let result else { return }  // transport error: keep what we have, retry next appear
        let t = now()
        switch result.status {
        case 401:
            // Bad token (the fetcher already cleared the matching cache
            // entry): keep the previous meta so the next appear retries
            // with a fresh token instead of a 6-hour "no photo" marker.
            return
        case 200:
            guard let data, let img = NSImage(data: data) else { return }
            let meta = Meta(etag: result.etag, fetchedAt: t, maxAge: result.maxAge ?? defaultMaxAge, none: false)
            store(key, meta: meta, image: data)
            publish(key, img)
        case 304:
            if var m = metas[key] {
                guard m.none || hasUsableImage(key) else {
                    // Validated a slot with nothing to show: drop the
                    // validators so the next pass fetches unconditionally.
                    metas[key] = nil
                    enqueue(key)
                    return
                }
                m.fetchedAt = t
                m.maxAge = result.maxAge ?? m.maxAge
                store(key, meta: m, image: nil)
            } else {
                // No validators were sent (none could be): a 304
                // answers nothing — fetch unconditionally instead of
                // caching an empty slot.
                enqueue(key)
            }
        case 404:
            store(key, meta: Meta(etag: nil, fetchedAt: t, maxAge: noneMaxAge, none: true), image: nil)
            removeImage(key)
            publish(key, nil)
        default:
            // 403/429/5xx: back off like a miss so the list doesn't hammer.
            let m = Meta(etag: metas[key]?.etag, fetchedAt: t, maxAge: noneMaxAge, none: metas[key]?.none ?? true)
            metas[key] = m
        }
    }

    private func publish(_ key: String, _ image: NSImage?) {
        slots[key]?.set(image)
        for s in aliases[key] ?? [] { s.set(image) }
    }

    // MARK: disk

    private func fileBase(_ key: String) -> URL? {
        guard let cacheDir else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent(String(digest.prefix(32)))
    }

    private var memory: [String: NSImage] = [:]

    /// Read one key's backing off-main (meta + image bytes; image
    /// decode stays on MainActor). True when a read started (or is
    /// already running); false for memory-only stores.
    private func startDiskLoad(_ key: String) -> Bool {
        guard let base = fileBase(key) else { return false }
        guard !diskLoading.contains(key) else { return true }
        diskLoading.insert(key)
        let gen = accountGeneration
        Task { [weak self] in
            let loaded = await Task.blocking(priority: .utility) {
                Self.readDisk(base: base)
            }.value
            self?.finishDiskLoad(key: key, meta: loaded.0, imageData: loaded.1, generation: gen)
        }
        return true
    }

    /// Blocking read (off-main only): decoded meta + raw image bytes.
    nonisolated private static func readDisk(base: URL) -> (Meta?, Data?) {
        var meta: Meta?
        if let data = try? Data(contentsOf: base.appendingPathExtension("json")) {
            meta = try? JSONDecoder().decode(Meta.self, from: data)
        }
        let image = try? Data(contentsOf: base.appendingPathExtension("img"))
        return (meta, image)
    }

    private func finishDiskLoad(key: String, meta: Meta?, imageData: Data?, generation: Int) {
        diskLoading.remove(key)
        // Landed after an account reset — dropped, never stored under
        // the new account (same rule as fetches).
        guard generation == accountGeneration else {
            if wanted.remove(key) != nil { /* dropped with the account */ }
            return
        }
        if let meta { metas[key] = meta }
        if let imageData, let img = NSImage(data: imageData) {
            memory[key] = img
            diskKnown.insert(key)
            slots[key]?.set(img)
            for s in aliases[key] ?? [] { s.set(img) }
        }
        enforceBounds()
        if wanted.remove(key) != nil {
            // The backing answered: decide against what it said. No
            // meta means no cache at all — fetch (re-entering the
            // decision would spin another disk read forever).
            if metas[key] != nil { requestKey(key) } else { enqueue(key) }
        }
    }

    /// Oldest idle key goes past the cap (live fetches, queued keys
    /// and in-flight disk decisions are never evicted).
    /// Oldest idle key goes past the cap (live fetches, queued keys,
    /// in-flight disk decisions — and the key just created, whose
    /// fetch is about to queue — are never evicted).
    private func enforceBounds(except protected: String? = nil) {
        guard slotOrder.count > Self.maxSlots else { return }
        var kept: [String] = []
        kept.reserveCapacity(Self.maxSlots)
        var evict = slotOrder.count - Self.maxSlots
        for key in slotOrder {
            if evict > 0, key != protected, slots[key] != nil,
               !running.contains(key), !pending.contains(key),
               !diskLoading.contains(key), !wanted.contains(key)
            {
                evict -= 1
                slots[key] = nil
                metas[key] = nil
                memory[key] = nil
                aliases[key] = nil
                diskKnown.remove(key)
            } else {
                kept.append(key)
            }
        }
        slotOrder = kept
    }

    private func store(_ key: String, meta: Meta, image: Data?) {
        metas[key] = meta
        if let image, let img = NSImage(data: image) { memory[key] = img }
        enforceBounds()
        guard let base = fileBase(key) else { return }
        let imgURL = base.appendingPathExtension("img")
        let metaURL = base.appendingPathExtension("json")
        let imageData = image
        let metaData = try? JSONEncoder().encode(meta)
        let hasImage = image != nil
        Task { [weak self] in
            let ok = await Task.blocking(priority: .utility) { () -> Bool in
                var ok = true
                if let imageData {
                    do { try imageData.write(to: imgURL, options: .atomic) } catch { ok = false }
                }
                if let metaData {
                    do { try metaData.write(to: metaURL, options: .atomic) } catch { ok = false }
                }
                return ok
            }.value
            // Disk truth, back on MainActor: only bytes that landed
            // count as a usable image for validators.
            if ok, hasImage { self?.diskKnown.insert(key) }
            else if !ok { self?.diskKnown.remove(key) }
        }
    }

    private func removeImage(_ key: String) {
        memory[key] = nil
        diskKnown.remove(key)
        guard let base = fileBase(key) else { return }
        let imgURL = base.appendingPathExtension("img")
        Task.blocking(priority: .utility) {
            try? FileManager.default.removeItem(at: imgURL)
        }
    }

    /// Photo bytes → ≤256 px JPEG (Graph can return 648 px originals).
    nonisolated static func downscale(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}

// MARK: - Graph fetcher

/// GET /users/{key}/photo/$value with If-None-Match. The Graph token is
/// cached for a few minutes so a list of avatars doesn't hit the
/// keychain per row. Never logs the token or URL.
enum GraphPhotoFetcher {
    private static let lock = NSLock()
    /// S2: cached tokens are bound to the profile that loaded them —
    /// account B never receives account A's token, and a 401 only
    /// clears the entry whose token failed (a newer token fetched
    /// meanwhile survives). Small map (one entry per signed-in
    /// account); the oldest entry goes past the cap.
    private static var cached: [(profile: String, token: String, at: Date)] = []
    /// Entries kept (account lists are tiny; the cap is backstop only).
    static var cacheCap = 8
    /// Cache TTL (5 minutes); shrinkable in tests.
    static var tokenTTL: TimeInterval = 300
    /// Clock seam (tests pin expiry without waiting).
    static var now: () -> Date = { Date() }
    /// Own ephemeral session (never .shared): no ambient cookies or
    /// credential storage, and the redirect delegate revalidates before
    /// the photo Bearer token is forwarded (S1 + P2-B02).
    private static let session: URLSession = URLSession(
        configuration: CredentialedSession.configuration(),
        delegate: CredentialedRedirectDelegate(services: [.graph]),
        delegateQueue: nil)

    static func token() throws -> String {
        let profile = CoreLocal.activeProfileID()
        let ctx = try CoreReads.production()
        return try token(profile: profile) {
            try CoreReads.graphToken(
                profile: profile, code: "photo", ctx: ctx)
        }
    }

    /// Profile-keyed token over an injected loader (same cache the
    /// live path uses; tests drive it without the keychain).
    static func token(
        profile: String, load: () throws -> String
    ) throws -> String {
        let name = TomlConfig.normalize(profile)
        lock.lock()
        if let c = cached.first(where: { $0.profile == name }),
           now().timeIntervalSince(c.at) < tokenTTL
        {
            lock.unlock()
            return c.token
        }
        lock.unlock()
        let t = try load()
        lock.lock()
        cached.removeAll { $0.profile == name }
        if cached.count >= cacheCap { cached.removeFirst() }
        cached.append((name, t, now()))
        lock.unlock()
        return t
    }

    /// 401 handling: clear only the entry whose token failed. Newer
    /// tokens (another profile, or a refresh that landed first) are kept.
    static func noteUnauthorized(token: String) {
        lock.lock()
        defer { lock.unlock() }
        cached.removeAll { $0.token == token }
    }

    /// Drop every cached token (switch, sign-out).
    static func invalidateAll() {
        invalidate(profile: nil)
    }

    /// Drop one profile's cached token (switch/removal), or all.
    static func invalidate(profile: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let profile {
            cached.removeAll {
                $0.profile == TomlConfig.normalize(profile)
            }
        } else {
            cached.removeAll()
        }
    }

    @Sendable static func fetch(userKey: String, etag: String?) throws -> PhotoFetchResult {
        guard let url = try? CredentialedOrigin.validated(
            CoreReads.graphBase + ContactReads.userPath(userKey) + "/photo/$value",
            for: .graph)
        else {
            return PhotoFetchResult(status: 404)
        }
        let tok = try token()
        var req = URLRequest(url: url)
        req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        if let etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let request = req
        let session = Self.session
        let result = try SyncBridge.run {
            let (data, resp) = try await session.data(for: request)
            let http = resp as? HTTPURLResponse
            return PhotoFetchResult(
                status: http?.statusCode ?? 0, data: data,
                etag: http?.value(forHTTPHeaderField: "ETag"),
                maxAge: http?.value(forHTTPHeaderField: "Cache-Control").flatMap(parseMaxAge))
        }
        if result.status == 401 { noteUnauthorized(token: tok) }
        return result
    }

    static func parseMaxAge(_ header: String) -> TimeInterval? {
        for part in header.split(separator: ",") {
            let t = part.trimmingCharacters(in: .whitespaces)
            // `max-age=0` is valid (immediately stale); negatives and
            // garbage fall back to the default.
            if t.hasPrefix("max-age="), let v = TimeInterval(t.dropFirst(8)), v >= 0 { return v }
        }
        return nil
    }
}

// MARK: - Demo photos

/// Abstract generated portraits for demo people: layered gradient
/// circles per person (no faces, no real images).
enum DemoPhotos {
    static func png(for userKey: String) -> Data? {
        guard ContactDemo.entries.contains(where: { $0.profile.id == userKey.lowercased() }) else { return nil }
        let seed = userKey.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value }
        let size = 256
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        func hue(_ shift: UInt32) -> CGColor {
            let h = CGFloat((seed >> shift) % 360) / 360
            return NSColor(calibratedHue: h, saturation: 0.55, brightness: 0.85, alpha: 1).cgColor
        }
        let a = hue(0), b = hue(9), c = hue(17)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        if let g = CGGradient(colorsSpace: space, colors: [a, b] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: size, y: size), options: [])
        }
        ctx.setFillColor(c.copy(alpha: 0.75) ?? c)
        let r = CGFloat(60 + seed % 40)
        ctx.fillEllipse(in: CGRect(x: CGFloat(seed % 120), y: CGFloat((seed >> 4) % 120), width: r * 2, height: r * 2))
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.25))
        ctx.fillEllipse(in: CGRect(x: CGFloat((seed >> 7) % 160), y: CGFloat((seed >> 11) % 160), width: r, height: r))
        guard let img = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, img, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}
