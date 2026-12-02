// MessageSearchStore.swift — om-ja-search lane: Graph MESSAGE search state.
//
// INPUT API (what the jump palette drives):
//   store.search(query:) — fresh search from window 0 (replaces hits)
//   store.loadMore()     — append the next window via next_from (deduped)
//   store.retry()        — re-run the last query (error-state Try Again)
//   store.clear()        — drop query + hits (blank query, scope switch)
import Foundation

/// Where the current hits came from (gap-g6g7: palette source badge).
public enum SearchSource: String, Sendable, Equatable {
    case none
    case online
    case offline
    case mixed
}

/// Searches Teams messages via ostmac-core and pages the windows.
///
/// Default searcher calls `RustCore.search` (blocking FFI + network) on a
/// detached task. Tests inject a mock searcher.
///
/// Offline-first (gap-g6g7): when `local` is attached, every search runs
/// the on-device index synchronously first (instant local hits, timed in
/// `offlineMs`), then merges online results ABOVE the offline-only extras.
/// A network failure with local hits keeps the local hits (`source ==
/// .offline`, no error); without local hits the error surfaces as before.
/// No `local` attached = legacy online-only behavior exactly.
@MainActor
public final class MessageSearchStore: ObservableObject {
    /// Sync search (runs off-main). Throws `CoreCallError` on core failure.
    public typealias Searcher = @Sendable (String, Int32, Int32) throws -> SearchResponse

    /// Server-ranked hits for the last submitted query (no client filter).
    @Published public private(set) var hits: [SearchHit] = []
    /// Fresh search in flight.
    @Published public private(set) var isSearching = false
    /// Next-window fetch in flight.
    @Published public private(set) var loadingMore = false
    /// Last failure (nil when clear).
    @Published public private(set) var error: String?
    /// Server total, when reported.
    @Published public private(set) var total: Int?
    /// True while another window exists.
    @Published public private(set) var more = false
    /// Cursor for the next window; nil = exhausted.
    public private(set) var nextFrom: Int?
    /// Last submitted query (trimmed; retry re-runs it).
    public private(set) var lastQuery = ""
    /// Hit provenance for the palette source badge.
    @Published public private(set) var source: SearchSource = .none
    /// Ids of hits the server returned (additive, P2b fixes): the rest
    /// came from the on-device index only ("On This Mac" row badge).
    @Published public private(set) var onlineIDs: Set<String> = []
    /// Wall ms of the synchronous local-index pass (nil = no local
    /// attached, or blank query). Mirrors `LocalSearchStore.lastQueryMs`.
    @Published public private(set) var offlineMs: Double?

    /// Graph's per-request hit cap (core clamps larger sizes to this).
    public nonisolated static let pageSize: Int32 = 25

    /// Attached on-device index (AppState owns both halves). Nil =
    /// online-only (legacy behavior, all legacy tests).
    public var local: LocalSearchStore?
    /// Chat/channel id → display name for `in:` matching (SHORTCUTS-R2;
    /// nil = ids only). Set by AppState alongside the store.
    public var chatName: ((String) -> String?)?
    /// Thread unread answer for `/unread` (SHORTCUTS-R2; nil = no thread
    /// is unread). Set by AppState alongside the store.
    public var isUnread: ((String) -> Bool)?
    /// Saved-messages rows for `/saved` (SHORTCUTS-R2; nil = none saved).
    /// Set by AppState alongside the store.
    public var savedHits: (() -> [SearchHit])?

    private let searcher: Searcher
    private var generation = 0
    /// Authoritative online rows across all loaded windows (each page
    /// appends here; the composite below re-derives from this + the
    /// local window after every page — online pages never strand
    /// below local extras).
    private var onlineRows: [SearchHit] = []
    /// Last reported server total (the local advance of `loadMore`
    /// recomputes the composite against this).
    private var lastServerTotal: Int?

    public init(
        searcher: @escaping Searcher = { query, from, size in
            try RustCore.search(query: query, from: from, size: size)
        }
    ) {
        self.searcher = searcher
    }

    /// Fresh search from window 0; replaces hits. Blank queries clear
    /// without touching core. Stale completions are dropped, so fast
    /// typing always lands on the newest query. With `local` attached,
    /// the local pass runs first (hits visible instantly), then online
    /// merges above the offline-only extras.
    public func search(query: String) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        generation += 1
        let gen = generation
        guard !q.isEmpty else {
            hits = []
            isSearching = false
            loadingMore = false
            error = nil
            total = nil
            more = false
            nextFrom = nil
            lastQuery = ""
            source = .none
            onlineIDs = []
            offlineMs = nil
            onlineRows = []
            lastServerTotal = nil
            local?.clear()
            return
        }
        lastQuery = q
        isSearching = true
        loadingMore = false
        error = nil
        onlineRows = []
        lastServerTotal = nil
        let parsed = MessageSearchQuery.parse(q)
        // `/saved` serves the saved-messages list, not search hits: no
        // local pass, no server window. Free text filters
        // sender/preview; `from:`/`in:`/`date:`/`/unread` narrow saved
        // rows with the same predicates as every other surface.
        if parsed.slash == .saved {
            let all = savedHits?() ?? []
            let needle = MessageSearchQuery.fold(parsed.text)
            let rows = all.filter {
                (needle.isEmpty || MessageSearchQuery.fold(
                    "\($0.sender) \($0.preview) \($0.subject ?? "")"
                ).contains(needle))
                    && parsed.matches($0, chatName: chatName, isUnread: isUnread)
            }
            hits = rows
            total = rows.count
            more = false
            nextFrom = nil
            source = .offline
            onlineIDs = []
            offlineMs = nil
            isSearching = false
            return
        }
        // Operators/slash alone carry no server text (blank-to-core never
        // fetches): the local pass below is the whole answer.
        let serverText = parsed.text
        // Offline-first pass (synchronous, instant): local hits show
        // immediately, then the online window merges above them.
        var localHits: [SearchHit] = []
        if let local {
            await local.search(query: q)
            guard gen == generation else { return } // superseded
            localHits = local.hits
            offlineMs = local.lastQueryMs
            // An empty local pass never clears the rows on screen: the
            // previous results stay (under "Searching online…") until
            // the server window replaces them — no spinner flash per
            // keystroke.
            if !(localHits.isEmpty && !hits.isEmpty) {
                hits = localHits
                total = local.total
                more = false
                nextFrom = nil
                source = localHits.isEmpty ? .none : .offline
                onlineIDs = []
            }
        } else {
            offlineMs = nil
        }
        if serverText.isEmpty {
            // No server window for operators/slash alone: answer what the
            // local pass found (or clear the stale rows when it found
            // nothing — no "searching online" follows).
            isSearching = false
            if localHits.isEmpty {
                hits = []
                total = nil
                more = false
                nextFrom = nil
                source = .none
                onlineIDs = []
            }
            return
        }
        let searcher = searcher
        do {
            let response = try await Task.blocking {
                try searcher(serverText, 0, Self.pageSize)
            }.value
            guard gen == generation else { return } // superseded
            // Client-side operator predicates: Graph ranks the free text;
            // `from:`/`in:`/`date:`/`/unread` narrow here, identically to
            // the on-device index.
            let page = Self.deduped(response.hits.filter {
                parsed.matches($0, chatName: chatName, isUnread: isUnread)
            })
            onlineRows = page
            lastServerTotal = response.total
            // Unfiltered queries keep the server total verbatim (legacy
            // numbers); filtered totals count the rows on screen.
            rebuildComposite(
                serverTotal: parsed.hasFilters ? page.count : response.total)
            more = response.more
            nextFrom = response.next_from
            isSearching = false
        } catch {
            guard gen == generation else { return } // superseded
            isSearching = false
            onlineIDs = []
            if !localHits.isEmpty {
                // Airplane mode: local hits stand, no error banner.
                hits = localHits
                total = local?.total
                more = false
                nextFrom = nil
                source = .offline
            } else {
                hits = []
                total = nil
                more = false
                nextFrom = nil
                source = .none
                self.error = Self.message(for: error)
            }
        }
    }

    /// True while either source has another window and no fetch is in
    /// flight: the online cursor (validated before narrowing) or the
    /// local chain — operator-only and offline answers page locally.
    public var canLoadMore: Bool {
        (Self.validatedCursor(nextFrom) != nil || local?.canLoadMore == true)
            && !isSearching && !loadingMore
    }

    /// Append the next window from each source that has one (overlap
    /// deduped by composite row id, server rows authoritative). No-op
    /// without a cursor or local window, or while a fetch is in flight.
    /// A mid-chain failure keeps the loaded hits with the error surfaced
    /// and the cursor intact — tapping again retries the same window.
    public func loadMore() async {
        guard canLoadMore else { return }
        let parsed = MessageSearchQuery.parse(lastQuery)
        loadingMore = true
        error = nil
        let gen = generation
        defer { loadingMore = false }
        // Local chain first (independent of the server chain).
        if local?.canLoadMore == true {
            await local?.loadMore()
            guard gen == generation else { return } // superseded
            rebuildComposite(
                serverTotal: parsed.hasFilters ? onlineRows.count : lastServerTotal)
        }
        // Online chain (validated cursor — Int32() would trap).
        if let cursor = Self.validatedCursor(nextFrom), !parsed.text.isEmpty {
            let searcher = searcher
            do {
                let response = try await Task.blocking {
                    try searcher(parsed.text, cursor, Self.pageSize)
                }.value
                guard gen == generation else { return } // superseded
                let page = Self.deduped(response.hits.filter {
                    parsed.matches($0, chatName: chatName, isUnread: isUnread)
                })
                onlineRows = Self.merged(onlineRows, page)
                lastServerTotal = response.total
                rebuildComposite(
                    serverTotal: parsed.hasFilters ? onlineRows.count : response.total)
                more = response.more
                nextFrom = response.next_from
            } catch {
                guard gen == generation else { return } // superseded
                self.error = Self.message(for: error)
            }
        }
    }

    /// Re-run the last query (empty-state Try Again). No-op without one.
    public func retry() {
        guard !lastQuery.isEmpty else { return }
        Task { await search(query: lastQuery) }
    }

    /// Drop the query + hits (scope switch back to chats).
    public func clear() {
        generation += 1
        hits = []
        isSearching = false
        loadingMore = false
        error = nil
        total = nil
        more = false
        nextFrom = nil
        lastQuery = ""
        source = .none
        onlineIDs = []
        offlineMs = nil
        onlineRows = []
        lastServerTotal = nil
        local?.clear()
    }

    /// Pure append: new windows first, existing ids win on overlap.
    public nonisolated static func merged(_ old: [SearchHit], _ new: [SearchHit]) -> [SearchHit] {
        let known = Set(old.map(\.id))
        return old + new.filter { !known.contains($0.id) }
    }

    /// Dedupe one window by composite id (overlap within `new`
    /// survives `merged` — first row wins).
    nonisolated static func deduped(_ rows: [SearchHit]) -> [SearchHit] {
        var seen = Set<String>()
        return rows.filter { seen.insert($0.id).inserted }
    }

    /// Server cursor as the Int32 the searcher takes: absent, negative
    /// or unrepresentable cursors never advance (`Int32()` would trap).
    nonisolated static func validatedCursor(_ from: Int?) -> Int32? {
        guard let from, from >= 0, from <= Int(Int32.max) else { return nil }
        return Int32(from)
    }

    /// Composite merge after every page: authoritative online rows
    /// first, then local-only extras in local order. Overlap resolves
    /// to the server row (never a stale local copy, never a dupe);
    /// totals and provenance recompute from both sources every time.
    private func rebuildComposite(serverTotal: Int?) {
        let ids = Set(onlineRows.map(\.id))
        let extras = (local?.hits ?? []).filter { !ids.contains($0.id) }
        hits = onlineRows + extras
        // Unfiltered totals keep the server number verbatim (legacy);
        // filtered totals count the rows on screen.
        total = (serverTotal ?? onlineRows.count) + extras.count
        source = onlineRows.isEmpty
            ? (extras.isEmpty ? .none : .offline)
            : (extras.isEmpty ? .online : .mixed)
        onlineIDs = ids
    }

    static func message(for error: Error) -> String {
        if case CoreCallError.failed(let m) = error { return m }
        return String(describing: error)
    }
}
