// ImagePreload.swift — om-imgpreload: look-ahead image prefetch so chats
// never show loading indicators.
//
// The timeline reports its visible bubble ids; the policy mines a window
// around the viewport (lookBehind above + lookAhead below), orders window
// images nearest-first (photos before emoticons at the same distance),
// and the preloader fills RichMediaCache (memory + disk — the same layer
// RemoteImage reads) ahead of the scroll. Fetches that drift past the
// window edge by more than farMargin cancel outright (their cache
// in-flight drops too, so bandwidth follows the reader).
//
// Counters live in Diagnostics only (DiagnosticsFormat.preloadLine);
// chats never show counts, and the chat list is untouched.
import Combine
import Foundation

/// Pure prefetch-window decisions (testable without actors or views).
public enum ImagePreloadPolicy {
    /// Messages below the viewport to prefetch (scroll direction).
    public static let lookAhead = 8
    /// Messages above the viewport to prefetch (scroll-back).
    public static let lookBehind = 4
    /// In-flight prefetches surviving past the window edge. Beyond
    /// window ± farMargin, fetches cancel.
    public static let farMargin = 16
    /// Simultaneous prefetch fills (bandwidth cap).
    public static let maxConcurrent = 4

    /// One image to prefetch, in priority order.
    public struct Target: Sendable, Hashable {
        public let messageIndex: Int
        public let messageID: String
        public let url: String
        /// Viewport steps away (0 = on screen).
        public let distance: Int
        public let isEmoticon: Bool
        public var key: String { RichMediaCache.key(url: url, messageID: messageID) }
    }

    /// Viewport span over the thread (min..max visible index); nil when
    /// nothing has appeared yet (initial land).
    public static func viewportRange(
        messages: [ChatMessage], visibleIDs: Set<String>
    ) -> Range<Int>? {
        var lo: Int?
        var hi: Int?
        for (i, m) in messages.enumerated() where visibleIDs.contains(m.id) {
            lo = min(lo ?? i, i)
            hi = max(hi ?? i, i)
        }
        guard let lo, let hi else { return nil }
        return lo ..< (hi + 1)
    }

    /// Prefetch window: lookBehind above the viewport through lookAhead
    /// below it, clamped to the thread. With no viewport yet, the tail
    /// (the reader lands at the bottom). Caps clamp at zero and both
    /// viewport ends clamp into the thread first: a stale viewport
    /// outside the thread (or a negative cap) must never form an
    /// inverted range.
    public static func window(
        messageCount: Int, viewport: Range<Int>?,
        lookAhead: Int = lookAhead, lookBehind: Int = lookBehind
    ) -> Range<Int> {
        guard messageCount > 0 else { return 0 ..< 0 }
        let ahead = max(0, lookAhead)
        let behind = max(0, lookBehind)
        guard let vp = viewport else {
            return max(0, messageCount - ahead) ..< messageCount
        }
        let lo = min(max(vp.lowerBound, 0), messageCount)
        let hi = min(max(vp.upperBound, 0), messageCount)
        let low = min(lo, hi)
        let high = max(lo, hi)
        return max(0, low - behind) ..< min(messageCount, high + ahead)
    }

    /// Steps from an index to the viewport (0 inside it, or without one).
    public static func distance(index: Int, viewport: Range<Int>?) -> Int {
        guard let vp = viewport else { return 0 }
        if index < vp.lowerBound { return vp.lowerBound - index }
        if index >= vp.upperBound { return index - (vp.upperBound - 1) }
        return 0
    }

    /// Window images nearest-first (viewport distance, photos before
    /// emoticons, thread order), deduped by cache key.
    public static func targets(
        messages: [ChatMessage], visibleIDs: Set<String>,
        lookAhead: Int = lookAhead, lookBehind: Int = lookBehind
    ) -> [Target] {
        let vp = viewportRange(messages: messages, visibleIDs: visibleIDs)
        let w = window(
            messageCount: messages.count, viewport: vp,
            lookAhead: lookAhead, lookBehind: lookBehind)
        var out: [Target] = []
        for i in w {
            let d = distance(index: i, viewport: vp)
            for img in MessageRender.images(fromRaw: messages[i].raw) {
                out.append(Target(
                    messageIndex: i, messageID: messages[i].id,
                    url: img.url, distance: d, isEmoticon: img.isEmoticon))
            }
        }
        out.sort {
            ($0.distance, $0.isEmoticon ? 1 : 0, $0.messageIndex)
                < ($1.distance, $1.isEmoticon ? 1 : 0, $1.messageIndex)
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.key).inserted }
    }

    /// Keep-zone for scheduled prefetches: the window ± farMargin.
    /// Anything outside cancels (running) or drops (queued). Ends
    /// order and clamp like `window` (a negative margin or a stale
    /// window must never form an inverted range).
    public static func keepRange(
        window: Range<Int>, messageCount: Int, farMargin: Int = farMargin
    ) -> Range<Int> {
        guard messageCount > 0 else { return 0 ..< 0 }
        let m = max(0, farMargin)
        let low = min(window.lowerBound, window.upperBound)
        let high = max(window.lowerBound, window.upperBound)
        return max(0, low - m) ..< min(messageCount, high + m)
    }
}

/// Look-ahead prefetcher: fills RichMediaCache for the viewport window
/// nearest-first under a concurrency cap, cancelling far-off-screen
/// fetches. One instance serves the open thread
/// (ImagePreloadStore.shared); tests build their own.
public actor ImagePreloader {
    /// Counters (Diagnostics only — chats never show numbers).
    public struct Stats: Sendable, Equatable {
        /// Completed prefetch fills.
        public var prefetched = 0
        /// Window targets already cached at schedule time.
        public var hits = 0
        /// Far-off-screen fetches cancelled.
        public var cancelled = 0
        /// Fills running now.
        public var inFlight = 0
        /// Fills queued behind the concurrency cap.
        public var pending = 0
        public var isIdle: Bool { inFlight == 0 && pending == 0 }
    }

    private struct Entry {
        let task: Task<Data, Error>
        let target: ImagePreloadPolicy.Target
        let epoch: Int
    }

    /// Hit-key budget: the set only dedupes repeat sightings, so it must
    /// not grow with every distinct image ever prefetched.
    public static let maxHitKeys = 512

    private let cache: RichMediaCache
    private let maxConcurrent: Int
    private var running: [String: Entry] = [:]
    /// Keys pulled out of `pending` with a fill decision still in flight
    /// across an `await` (the slot reservation): neither re-queueable nor
    /// launchable until the check below the suspension settles.
    private var reserved: Set<String> = []
    private var pending: [ImagePreloadPolicy.Target] = []
    private var hitKeys = Set<String>()
    private var hitOrder: [String] = []
    /// Coalescing token: every `update` claims a new generation; work that
    /// suspended under an older one aborts instead of evicting the newer
    /// update's replacements.
    private var generation = 0
    /// Scope (chat/account) the queued work belongs to. A scope change
    /// drops every old target before queueing new ones.
    private var scopeID: String?
    private var lastFirstID: String?
    private var lastCount = 0
    private var epoch = 0
    private var prefetched = 0
    private var hits = 0
    private var cancelled = 0
    private var lastFetcher: RichMediaCache.Fetcher
    /// Completion publisher: the view store sets this so counter changes
    /// from fill completions (which happen outside any `update` call)
    /// reach Diagnostics without polling.
    private var statsHandler: (@Sendable (Stats) -> Void)?

    public init(
        cache: RichMediaCache = .shared,
        maxConcurrent: Int = ImagePreloadPolicy.maxConcurrent,
        fetcher: @escaping RichMediaCache.Fetcher = { try await RichMediaCache.defaultFetch(url: $0) }
    ) {
        self.cache = cache
        self.maxConcurrent = max(1, maxConcurrent)
        self.lastFetcher = fetcher
    }

    public func snapshot() -> Stats {
        Stats(
            prefetched: prefetched, hits: hits, cancelled: cancelled,
            inFlight: running.count, pending: pending.count)
    }

    /// Completion-stats subscriber (the view store mirrors `stats` here).
    public func setStatsHandler(_ h: (@Sendable (Stats) -> Void)?) {
        statsHandler = h
    }

    /// Reschedule around the current viewport: cancel fetches past the
    /// keep-zone, queue window misses nearest-first, pump the cap.
    /// `scope` names the chat/account the thread belongs to; a change
    /// discards every target queued under the previous one. Nil means
    /// the caller tracks no scope (no reset, as before).
    public func update(
        messages: [ChatMessage], visibleIDs: Set<String>,
        fetcher: RichMediaCache.Fetcher? = nil,
        lookAhead: Int = ImagePreloadPolicy.lookAhead,
        lookBehind: Int = ImagePreloadPolicy.lookBehind,
        farMargin: Int = ImagePreloadPolicy.farMargin,
        scope: String? = nil
    ) async {
        if let fetcher { lastFetcher = fetcher }
        generation += 1
        let gen = generation
        if let scope, scope != scopeID {
            await resetScope(to: scope)
            guard gen == generation else { return }
        } else if scopeID == nil {
            scopeID = scope
        }
        // History prepended (older bubbles loaded above): queued indices
        // shifted, so drop the queue and reindex in-flight targets by
        // stable message ID instead of cancelling live fills.
        let firstID = messages.first?.id
        if let prev = lastFirstID, prev != firstID,
           messages.count >= lastCount, !running.isEmpty
        {
            pending.removeAll()
            let byID = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ($1.id, $0) })
            for (key, entry) in running {
                if let idx = byID[entry.target.messageID] {
                    let t = entry.target
                    running[key] = Entry(
                        task: entry.task,
                        target: ImagePreloadPolicy.Target(
                            messageIndex: idx, messageID: t.messageID, url: t.url,
                            distance: t.distance, isEmoticon: t.isEmoticon),
                        epoch: entry.epoch)
                }
            }
        }
        lastFirstID = firstID
        lastCount = messages.count
        let vp = ImagePreloadPolicy.viewportRange(messages: messages, visibleIDs: visibleIDs)
        let w = ImagePreloadPolicy.window(
            messageCount: messages.count, viewport: vp,
            lookAhead: lookAhead, lookBehind: lookBehind)
        let keep = ImagePreloadPolicy.keepRange(
            window: w, messageCount: messages.count, farMargin: farMargin)
        // Cancel far-off-screen in-flight (their cache fetch drops too,
        // so bandwidth follows the reader). A newer update supersedes
        // this one: abort at each suspension instead of evicting its
        // replacements.
        for (key, entry) in running where !keep.contains(entry.target.messageIndex) {
            entry.task.cancel()
            await cache.cancel(key: key)
            guard gen == generation else { return }
            running[key] = nil
            cancelled += 1
        }
        pending.removeAll { !keep.contains($0.messageIndex) }
        // Queue window misses nearest-first (fresh distances under the
        // current viewport, so a shifted window re-prioritizes).
        // Membership is re-checked after every suspension: a newer update
        // may have queued or launched the same key meanwhile.
        for t in ImagePreloadPolicy.targets(
            messages: messages, visibleIDs: visibleIDs,
            lookAhead: lookAhead, lookBehind: lookBehind)
        {
            guard gen == generation else { return }
            if running[t.key] != nil || reserved.contains(t.key)
                || pending.contains(where: { $0.key == t.key }) { continue }
            if await cache.cached(url: t.url, messageID: t.messageID) != nil {
                guard gen == generation else { return }
                if running[t.key] == nil, !reserved.contains(t.key),
                   insertHit(t.key) { hits += 1 }
                continue
            }
            guard gen == generation else { return }
            if running[t.key] != nil || reserved.contains(t.key)
                || pending.contains(where: { $0.key == t.key }) { continue }
            pending.append(t)
        }
        pending.sort {
            Self.rank($0, viewport: vp) < Self.rank($1, viewport: vp)
        }
        await pump(gen: gen)
    }

    /// Drop every target of the previous scope (chat/account switch).
    private func resetScope(to scope: String) async {
        scopeID = scope
        for (key, entry) in running {
            entry.task.cancel()
            await cache.cancel(key: key)
            cancelled += 1
        }
        running.removeAll()
        reserved.removeAll()
        pending.removeAll()
        lastFirstID = nil
        lastCount = 0
    }

    /// Bounded hit dedupe (FIFO eviction past the budget).
    private func insertHit(_ key: String) -> Bool {
        guard hitKeys.insert(key).inserted else { return false }
        hitOrder.append(key)
        if hitOrder.count > Self.maxHitKeys {
            let drop = hitOrder.count - Self.maxHitKeys
            for k in hitOrder.prefix(drop) { hitKeys.remove(k) }
            hitOrder.removeFirst(drop)
        }
        return true
    }

    private static func rank(
        _ t: ImagePreloadPolicy.Target, viewport: Range<Int>?
    ) -> (Int, Int, Int) {
        (ImagePreloadPolicy.distance(index: t.messageIndex, viewport: viewport),
         t.isEmoticon ? 1 : 0, t.messageIndex)
    }

    /// Start queued fills nearest-first up to the concurrency cap,
    /// re-checking the cache at launch (a bubble may have filled it).
    /// The key/slot reservation happens BEFORE the suspension: the key
    /// leaves `pending` and enters `reserved` atomically, so a newer
    /// update racing across the `await` can neither re-queue nor
    /// double-launch it. A pump orphaned by a newer update aborts
    /// instead of launching stale targets.
    private func pump(gen: Int) async {
        while running.count < maxConcurrent, !pending.isEmpty {
            let t = pending.removeFirst()
            guard running[t.key] == nil else { continue }
            guard reserved.insert(t.key).inserted else { continue }
            let hit = await cache.cached(url: t.url, messageID: t.messageID) != nil
            guard gen == generation else { reserved.remove(t.key); return }
            guard running[t.key] == nil else { reserved.remove(t.key); continue }
            reserved.remove(t.key)
            if hit {
                if insertHit(t.key) { hits += 1 }
                continue
            }
            if pending.contains(where: { $0.key == t.key }) { continue }
            launch(t)
        }
    }

    private func launch(_ t: ImagePreloadPolicy.Target) {
        epoch += 1
        let gen = epoch
        let key = t.key
        let cache = cache
        let fetcher = lastFetcher
        let task = Task<Data, Error> {
            try await cache.data(url: t.url, messageID: t.messageID, fetcher: fetcher)
        }
        running[key] = Entry(task: task, target: t, epoch: gen)
        Task {
            let result = await task.result
            await self.reap(key: key, epoch: gen, result: result)
        }
    }

    /// Completion of one fill: stale generations (cancelled, then
    /// relaunched by a scroll-back) never evict the new entry.
    /// Completions publish stats: fills land outside any `update` call,
    /// so without this the view store would show stale counters.
    private func reap(key: String, epoch gen: Int, result: Result<Data, Error>) async {
        guard let entry = running[key], entry.epoch == gen else { return }
        running[key] = nil
        if case .success = result { prefetched += 1 }
        await pump(gen: generation)
        statsHandler?(snapshot())
    }
}

/// View-layer prefetch driver: the timeline reschedules on every
/// visibility change; Diagnostics reads the counters. The shared
/// instance serves the open thread (cache keys are URL+message, so
/// cross-chat fills dedupe naturally).
@MainActor
public final class ImagePreloadStore: ObservableObject {
    public static let shared = ImagePreloadStore()

    @Published public private(set) var stats = ImagePreloader.Stats()
    private let preloader: ImagePreloader

    public init(
        cache: RichMediaCache = .shared,
        maxConcurrent: Int = ImagePreloadPolicy.maxConcurrent
    ) {
        preloader = ImagePreloader(cache: cache, maxConcurrent: maxConcurrent)
        // Completions land outside `update`: mirror them as they arrive.
        let p = preloader
        Task {
            await p.setStatsHandler { [weak self] s in
                Task { @MainActor [weak self] in self?.stats = s }
            }
        }
    }

    /// Reschedule around the current viewport (see ImagePreloader).
    /// `scope` names the chat/account (chat switch drops old targets).
    public func update(messages: [ChatMessage], visibleIDs: Set<String>, scope: String? = nil) {
        Task {
            await preloader.update(messages: messages, visibleIDs: visibleIDs, scope: scope)
            stats = await preloader.snapshot()
        }
    }
}
