// ConversationStore.swift — om-conv lane: state for one open chat.
//
// INPUT API (what the chat-list and realtime lanes drive):
//   store.open(chatID:chatName:) — load last-few-days window via core (replaces messages)
//   store.ingest(_ message:)      — upsert one realtime ChatMessage by id:
//                                  new id appends, known id updates content
//                                  in place (edit). THE realtime feed point.
//   store.ingestEdited(id:content:) — edit event carrying only new text
//   store.send(text:)             — post via core, optimistic own-bubble
//   store.toggleReaction(messageID:emoji:) — picker tap: add/remove one
//                                  emoji, optimistic, reverts on failure
//   store.applyReactions(id:reactions:) — realtime counts patch (no-op
//                                  on unknown ids, never appends)
//   store.edit(messageID:text:)   — edit own bubble via core (optimistic)
//   store.deleteMessage(id:)      — delete own bubble via core (optimistic tombstone)
//   store.ingestDeleted(id:)       — peer delete: tombstone (group) / drop (1:1)
// Shared model: ChatMessage (Models.swift) — history, send-echo, and
// realtime all use it; `id` is the match key for edits.
import Combine
import Foundation

@MainActor
public final class ConversationStore: ObservableObject {
    @Published public private(set) var messages: [ChatMessage] = []
    @Published public private(set) var loading = false
    @Published public private(set) var loadingMore = false
    @Published public private(set) var error: String?
    @Published public private(set) var didLoad = false
    @Published public private(set) var failedIDs: Set<String> = []
    /// Own messages whose delete the server did not confirm (MSGDELETE):
    /// the bubble is back with its text (a failure is never read as
    /// "gone"), the row shows the error and Retry.
    @Published public private(set) var deleteFailedIDs: Set<String> = []
    /// Wire for own-message delete (tests inject a fake; default = core).
    public var deleteTransport: @Sendable (_ chatID: String, _ messageID: String) throws -> Void = { chat, id in
        _ = try RustCore.deleteMessage(chatID: chat, messageID: id)
    }
    /// A background `refresh()` is running behind the bubbles on screen.
    @Published public private(set) var refreshing = false
    /// The last background refresh failed (bubbles stay; quiet notice).
    @Published public private(set) var refreshError: String?
    /// Armed quote-reply target (om-replies): set by the bubble Reply
    /// action, cleared by send/cancel/chat-switch. `send(text:)` posts
    /// through the reply path while set.
    @Published public private(set) var replyTarget: ChatMessage?
    /// Armed jump target (om-ja-search): the timeline scrolls to this
    /// bubble id, then consumes it via `clearJumpTarget`. Set by
    /// `open(seekMessageID:)` / `seek(messageID:)` once the id is
    /// loaded; cleared by open/close/chat-switch.
    @Published public private(set) var jumpTargetID: String?
    /// Armed jump miss (gap-g9): the id a seek could not find after
    /// exhausting its page budget (or with no cursor left). The
    /// timeline banners "message no longer available" until dismissed
    /// via `clearJumpMissed`; cleared by open/close/seek/chat-switch.
    @Published public private(set) var jumpMissedID: String?
    /// Last missed seek id this session (Diagnostics; survives the
    /// banner dismiss, cleared on account switch only).
    @Published public private(set) var lastMissedID: String?
    /// Session seek counters (Diagnostics jump-rate source). Every
    /// valid-id seek that runs to a verdict counts one attempt; page
    /// errors count as attempts with neither landed nor missed (a
    /// network failure is not an id mismatch).
    @Published public private(set) var seekAttempts = 0
    @Published public private(set) var seekLanded = 0
    @Published public private(set) var seekMissed = 0
    public private(set) var chatID: String?
    public private(set) var chatName: String?
    /// Header title: the resolved chat name, else the generic label —
    /// never the raw chat id (om-chatnames).
    public var headerTitle: String {
        if let n = chatName?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            return n
        }
        return "Conversation"
    }
    public private(set) var isDemo = false
    /// Own sender name (whoami display_name); nil until resolved or in demo.
    /// Stamps `isOwn` on history, pages, and realtime ingests.
    public private(set) var ownDisplayName: String?
    /// Stable owner principal (whoami id: Graph user id); nil until resolved.
    /// Reaction owner-matching consults this, never the display name.
    /// Demo seeds the canned owner MRI so the demo thread's "Me" reactor
    /// resolves without a sign-in.
    public private(set) var ownUserID: String?
    /// Local-send tap (e1-popout): fired with the appended bubble on
    /// every `send` (demo + live optimistic paths). The pop-out registry
    /// mirrors through it so an own-bubble appears in both windows.
    public var onLocalSend: ((ChatMessage) -> Void)?
    /// History tap (gap-g6g7): fired with each stamped batch that lands
    /// from a fetch (`open` pages, `seek` pages, `loadMore` pages,
    /// `showDemo`). AppState indexes batches into the offline search
    /// store. Fires on the caller's context; hop actors as needed.
    public var onHistory: ((String, [ChatMessage]) -> Void)?
    /// Delete tap (gap-g6g7): fired with (chatID, messageID) once a
    /// delete lands (demo path + confirmed core deletes; optimistic
    /// removals that restore never fire). AppState drops the offline
    /// index doc.
    public var onDelete: ((String, String) -> Void)?
    /// Owning account profile (gap-g2): nil = the active profile
    /// (every core call runs direct, unchanged). Account-window graphs
    /// stamp their account + inject the App's flip-flop runner, so
    /// history/sends/reacts land on the window's account.
    public var accountID: String?
    /// Profile-aware core-call wrapper (gap-g2). Default runs direct.
    public var coreRunner: any AccountCoreRunner = DirectAccountCoreRunner()
    private var openGeneration = 0
    /// Bumped when an open's fresh page replaces a stale snapshot (and
    /// its cursor): an older page requested from the snapshot cursor
    /// before that would land in front of the fresh page with a gap, so
    /// `loadMore` drops it.
    private var historyEpoch = 0
    /// In-flight optimistic mutations by message id (D7): a failure
    /// rolls back only while its own token still owns the row — a newer
    /// attempt, a chat/account switch, or a reopened list drops the
    /// claim, so a late failure can never rewrite another row.
    private struct PendingMutation: Sendable {
        let token: UUID
        let chatID: String?
        let accountID: String?
        let generation: Int
    }
    private var pendingEdits: [String: PendingMutation] = [:]
    /// Optimistic edit bodies by message id: rollback restores only when
    /// the row still carries the body this attempt applied (a newer edit
    /// or a realtime change wins over the stale snapshot).
    private var pendingEditBodies: [String: String] = [:]
    private var pendingDeletes: [String: PendingMutation] = [:]
    /// In-flight reaction mutation per message id + emoji: the pending
    /// direction, its claim, and the ownership the attempt took over.
    /// A failure restores exactly the captured hold; a server patch
    /// treats a pending emoji as unknown, never absent. A thread reset
    /// drops every claim, so a late failure stays silent.
    private struct PendingReaction: Sendable {
        let token: UUID
        let added: Bool
        let chatID: String?
        let accountID: String?
        let generation: Int
        let heldBefore: Set<String>?
    }
    private var pendingReactions: [String: [String: PendingReaction]] = [:]
    /// Emojis this session optimistically added per message id (D8): the
    /// toggle consults this first, because server reactor lists may be
    /// partial (counts without names) or not yet carry our add.
    private(set) var ownReacted: [String: Set<String>] = [:]

    /// Sendable hop for detached core calls: the runner + account
    /// travel as values (self is MainActor-bound, the calls run
    /// off-main). Capture once per func, wrap every `RustCore.*` site.
    private struct CoreHop: Sendable {
        let runner: any AccountCoreRunner
        let accountID: String?
        func run<T>(_ op: () throws -> T) throws -> T {
            try runner.run(op, accountID: accountID)
        }
    }

    private var coreHop: CoreHop {
        CoreHop(runner: coreRunner, accountID: accountID)
    }

    /// Opaque cursor for the next older page; nil = end of history.
    public private(set) var pageToken: String?
    /// Fresh-page cursor kept behind a cached snapshot cursor: a stale
    /// snapshot cursor that fails once falls back to it (histload).
    private var fallbackToken: String?
    /// Per-chat snapshot store (histload): nil = no caching (tests,
    /// pop-outs); AppState / account windows inject the account's.
    public var historyCache: MessageHistoryCache?

    public init() {}

    // MARK: - History window (om-history)

    /// Initial load covers the last few days: `open` pages back until
    /// the oldest message is older than the window (or the page cap /
    /// end of history hits). The server ignores `startTime=`
    /// (OSTMAC-PATCHES #7), so the window is enforced client-side over
    /// the page_token chain — no core time params needed.
    public nonisolated static let historyWindowHours: Double = 72
    /// Fetch bounds: one open / day-load never fires more page fetches
    /// than this, so long threads can't churn the view unboundedly.
    /// Open stays small (newest slice, fast land); older history pages
    /// back on scroll.
    public nonisolated static let openMaxPages = 2
    public nonisolated static let dayLoadMaxPages = 4
    /// Seek bound (om-ja-search): a jump-to-message never pages back
    /// more than this looking for its bubble (open-chain extra +
    /// already-open `seek` share the cap).
    public nonisolated static let seekMaxPages = 8

    /// Shared stamp parsers (om-s6-renderparse): one static set replaces
    /// the per-call allocs (same options, same results).
    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoFallback: DateFormatter = {
        let g = DateFormatter()
        g.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        g.timeZone = TimeZone(secondsFromGMT: 0)
        g.locale = Locale(identifier: "en_US_POSIX")
        return g
    }()

    /// Tolerant ISO8601 parse for server stamps (fractional
    /// "…T12:53:06.9690000Z" and plain "…T12:53:06Z"). Nil for
    /// garbage/empty (callers stop paging — never spin on it).
    public static func messageDate(_ iso: String) -> Date? {
        let t = iso.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        if let d = isoFrac.date(from: t) { return d }
        if let d = isoPlain.date(from: t) { return d }
        // Last resort: "yyyy-MM-dd'T'HH:mm:ss" prefix in UTC.
        guard t.count >= 19 else { return nil }
        return isoFallback.date(from: String(t.prefix(19)))
    }

    /// True once the loaded slice reaches past the window: oldest
    /// message older than `hours`, or its stamp unparseable (can't
    /// window garbage — stop after the current page). Empty keeps
    /// paging (blank pages cover nothing).
    public static func windowCovered(
        _ messages: [ChatMessage], now: Date = Date(), hours: Double = historyWindowHours
    ) -> Bool {
        guard let oldest = messages.first else { return false }
        guard let d = messageDate(oldest.timestamp) else { return true }
        return d <= now.addingTimeInterval(-hours * 3600)
    }

    /// True once a day-load chunk crossed into an earlier calendar day
    /// than it started on (`startDayKey` = dayKey of the oldest message
    /// before the chunk). Empty never counts as crossed.
    public static func dayChunkDone(startDayKey: String, messages: [ChatMessage]) -> Bool {
        guard let oldest = messages.first else { return false }
        return MessageRender.dayKey(oldest.timestamp) != startDayKey
    }

    /// Open a chat (histload): a cached snapshot (`historyCache`) paints
    /// instantly with no loading pane, then only the newest page is
    /// fetched and merged in by id behind the bubbles (`refreshing`).
    /// Without a snapshot: newest page (published immediately), then
    /// older pages until the window is covered (bounded by
    /// `openMaxPages`), replacing messages. Stale completions are
    /// dropped, so fast chat-switching always lands on the newest
    /// selection. An uncached open clears the previous thread up front:
    /// a failed open shows the error with retry, never stale bubbles
    /// under a new name. `seekMessageID` (om-ja-search) pages back past
    /// the window until that bubble loads (bounded by `seekMaxPages`),
    /// then arms `jumpTargetID` so the timeline lands on it.
    public func open(chatID: String, chatName: String? = nil, limit: Int32 = 50, seekMessageID: String? = nil) {
        // A11: a demo open of the already-seeded thread re-presents it
        // and never reaches core (no whoami, no page fetch). Opening a
        // different thread takes the full path — D6 per-thread resets
        // apply and the new thread's rows load (tests inject the runner;
        // production demo selections route through showDemo, never here).
        if isDemo, chatID == self.chatID {
            openGeneration += 1
            loading = false
            error = nil
            refreshError = nil
            return
        }
        persistHistory() // the chat being left (keeps realtime rows)
        // D6: per-thread metadata resets on ID change (stale names,
        // failed/pending rows, undo/forward state, fades, journals and
        // poll budgets never leak into the next thread).
        let changed = self.chatID != chatID
        // The outgoing chat's unsent rows park first (restored only by
        // the same chat under the same account).
        if changed { stashPending() }
        self.chatID = chatID
        if changed {
            self.chatName = chatName
            clearThreadState()
        } else if let n = chatName {
            self.chatName = n
        }
        // Baseline vs post-request deltas: the on-screen rows are the
        // baseline — they merge with the fresh page by id, never via
        // the journal. The journal records only rows and mutations
        // first observed after the GET starts, so a same-chat reload
        // can undo nothing and resurrect nothing. Named and nameless
        // reloads behave the same.
        journalBaselineIDs = Set(messages.map(\.id))
        arrivalJournal = []
        journalMutations = [:]
        journalDeletes = []
        journalReactions = [:]
        pendingJournalEdits = [:]
        journalingOpen = true
        pageToken = nil
        fallbackToken = nil
        loadingMore = false
        refreshError = nil
        error = nil
        replyTarget = nil
        jumpTargetID = nil
        jumpMissedID = nil
        openGeneration += 1
        let gen = openGeneration
        journalGeneration = gen
        var seek: String? = {
            let t = (seekMessageID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }()
        let cached = isDemo ? nil : historyCache?.load(chatID: chatID)
        if let cached {
            // Stored rows carry their own isOwn; restamp only with a
            // known name (a nil name would flip every own bubble).
            messages = ownDisplayName.map { Self.stampOwnership(cached.messages, ownName: $0, ownID: self.ownUserID) } ?? cached.messages
            pageToken = cached.pageToken
            loading = false
            didLoad = true
            refreshing = true
            if let s = seek, messages.contains(where: { $0.id == s }) {
                seekAttempts += 1
                seekLanded += 1
                jumpTargetID = s
                seek = nil
            }
        } else {
            messages = []
            loading = true
            refreshing = false
            // D6: a cache miss starts unloaded on a new thread (the
            // previous thread's `didLoad` must not linger under the new
            // name). Same-chat reloads keep the flag they had.
            if changed { didLoad = false }
        }
        // Parked unsent rows for this exact (account, chat) come back
        // now, so retry metadata survives a switch/close/reopen; rows
        // the server settled meanwhile stay skipped (no duplicates).
        restoreParked()
        let seekID = seek
        let hop = coreHop
        Task {
            // Best-effort identity (core-cached after first call); a stale
            // stored name still stamps when refresh fails. The stable id
            // travels with the name (reaction owner-matching + mutation
            // guards); an empty id stays nil (fail closed).
            let me: WhoamiResponse? = try? await Task.blocking(priority: .userInitiated) {
                try hop.run { try RustCore.whoami() }
            }.value
            guard gen == self.openGeneration else {
                self.finalizeJournalIfMine(gen)
                return
            } // superseded
            if let me {
                self.ownDisplayName = me.display_name
                self.ownUserID = me.id.isEmpty ? nil : me.id
            }
            do {
                let resp = try await Task.blocking(priority: .userInitiated) {
                    try hop.run { try RustCore.messages(chatID: chatID, limit: limit, profile: hop.accountID) }
                }.value
                guard gen == self.openGeneration else {
                    self.finalizeJournalIfMine(gen)
                    return
                }
                let stamped = Self.stampOwnership(resp.messages, ownName: self.ownDisplayName, ownID: self.ownUserID)
                var chainWindow = true
                if let cached {
                    let restamped = self.ownDisplayName == nil
                        ? self.messages : Self.stampOwnership(self.messages, ownName: self.ownDisplayName, ownID: self.ownUserID)
                    let fresh = Self.mergedFresh(stamped, into: restamped, keeping: self.unseenSentIDs)
                    self.noteSeen(stamped)
                    // In-flight optimistic mutations survive the merge
                    // like they do in refresh (same reapply rule).
                    let merged = self.reapplyPendingMutations(to: fresh.messages, chatID: chatID)
                    if merged != self.messages { self.messages = merged }
                    // D5: replay GET-window deltas the cached merge may
                    // have dropped (no-op for rows already incorporated).
                    let replayed = Self.replayJournal(
                        self.arrivalJournal, edits: self.pendingJournalEdits,
                        mutations: self.journalMutations, deletes: self.journalDeletes,
                        reactions: self.journalReactions, over: self.messages)
                    self.finalizeJournal()
                    if replayed != self.messages { self.messages = replayed }
                    if !self.messages.isEmpty { self.emptyQuietPolls = 0 }
                    if fresh.contiguous {
                        // Snapshot cursor stays (it continues before the
                        // cached oldest); the fresh one is its fallback.
                        chainWindow = false
                        self.fallbackToken = resp.page_token
                        if self.pageToken == nil, !cached.endOfHistory { self.pageToken = resp.page_token }
                    } else {
                        // Gap wider than one page: the snapshot is stale.
                        self.pageToken = resp.page_token
                        self.historyEpoch += 1 // drop older pages from the snapshot cursor
                    }
                    self.refreshing = false
                    if chainWindow { self.loadingMore = true }
                } else {
                    // D5: the fresh page predates GET-window arrivals —
                    // replay the journal over it instead of assigning.
                    self.messages = Self.replayJournal(
                        self.arrivalJournal, edits: self.pendingJournalEdits,
                        mutations: self.journalMutations, deletes: self.journalDeletes,
                        reactions: self.journalReactions, over: stamped)
                    self.finalizeJournal()
                    if !self.messages.isEmpty { self.emptyQuietPolls = 0 }
                    self.pageToken = resp.page_token
                }
                // EFFECTIVE rows to indexing/digest: the merged + replayed
                // list, never the raw page (it can re-index content the
                // journal just deleted or edited).
                self.onHistory?(chatID, self.messages)
                self.didLoad = true
                // Chain older pages until the window is covered.
                var pages = 1
                while chainWindow,
                      gen == self.openGeneration,
                      self.pageToken != nil,
                      !Self.windowCovered(self.messages),
                      pages < Self.openMaxPages
                {
                    guard let tok = self.pageToken else { break }
                    do {
                        let next = try await Task.blocking(priority: .userInitiated) {
                            try hop.run { try RustCore.messagesPage(chatID: chatID, pageToken: tok, limit: limit, profile: hop.accountID) }
                        }.value
                        guard gen == self.openGeneration else { return }
                        let stamped = Self.stampOwnership(next.messages, ownName: self.ownDisplayName, ownID: self.ownUserID)
                        self.messages = Self.prepend(stamped, to: self.messages)
                        self.onHistory?(chatID, stamped)
                        self.pageToken = next.page_token
                        pages += 1
                    } catch {
                        guard gen == self.openGeneration else { return }
                        self.error = String(describing: error)
                        break
                    }
                }
                // Seek-to-message (om-ja-search; gap-g9 verdict): page
                // back past the window until the target bubble loads
                // (bounded). Unfound targets arm the miss notice (never
                // a silent plain open); page errors surface `error`
                // with no miss (network failure ≠ id mismatch).
                var seekFound = false
                var seekPageError = false
                if let seek = seekID, gen == self.openGeneration {
                    var extra = 0
                    while gen == self.openGeneration,
                          !self.messages.contains(where: { $0.id == seek }),
                          self.pageToken != nil,
                          extra < Self.seekMaxPages
                    {
                        guard let tok = self.pageToken else { break }
                        do {
                            let next = try await Task.blocking(priority: .userInitiated) {
                                try hop.run { try RustCore.messagesPage(chatID: chatID, pageToken: tok, limit: limit, profile: hop.accountID) }
                            }.value
                            guard gen == self.openGeneration else { return }
                            let stamped = Self.stampOwnership(next.messages, ownName: self.ownDisplayName, ownID: self.ownUserID)
                            self.messages = Self.prepend(stamped, to: self.messages)
                            self.onHistory?(chatID, stamped)
                            self.pageToken = next.page_token
                            extra += 1
                        } catch {
                            guard gen == self.openGeneration else { return }
                            self.error = String(describing: error)
                            seekPageError = true
                            break
                        }
                    }
                    seekFound = gen == self.openGeneration
                        && self.messages.contains(where: { $0.id == seek })
                }
                guard gen == self.openGeneration else { return }
                self.loading = false
                self.loadingMore = false
                self.persistHistory()
                // Arm after the loading flip: the loading-change tail
                // land runs first, then the jump owns the viewport (its
                // onChange cancels the settle + scrolls to the bubble).
                if let seek = seekID {
                    self.seekAttempts += 1
                    if seekFound {
                        self.seekLanded += 1
                        self.jumpTargetID = seek
                    } else if !seekPageError, self.pageToken == nil {
                        // Definitive miss: the id is absent with no older
                        // page left. Hitting `seekMaxPages` with a cursor
                        // still remaining proves nothing — the run counts
                        // an attempt with no verdict, like a page error.
                        self.seekMissed += 1
                        self.jumpMissedID = seek
                        self.lastMissedID = seek
                    }
                }
            } catch {
                guard gen == self.openGeneration else { return }
                // A first-page failure ends the journal too: deltas stay
                // applied on screen, but no terminal-less journal survives
                // to pollute the next open.
                self.finalizeJournal()
                if cached != nil {
                    // Snapshot stays on screen; quiet refresh notice.
                    self.refreshing = false
                    self.refreshError = String(describing: error)
                } else {
                    self.loading = false
                    self.didLoad = true
                    self.error = String(describing: error)
                }
            }
        }
    }

    /// Pure open merge (histload): the fresh newest page over a cached
    /// snapshot. Contiguous (the page's oldest id is cached, or the page
    /// is empty) = `mergedNewest` (edits/deletes inside the page land,
    /// older cached rows and the snapshot cursor stay). Otherwise the
    /// gap is wider than one page: the page replaces the snapshot (plus
    /// local pending rows) and paging restarts from the fresh cursor.
    public static func mergedFresh(
        _ page: [ChatMessage], into cached: [ChatMessage], keeping unseen: Set<String> = []
    ) -> (messages: [ChatMessage], contiguous: Bool) {
        guard let first = page.first else { return (cached, true) }
        if cached.contains(where: { $0.id == first.id }) {
            return (mergedNewest(page, into: cached, keeping: unseen), true)
        }
        return (page + localTail(cached[...], notIn: page, keeping: unseen), false)
    }

    /// D5: replay an open-GET arrival journal over a fresh base (the
    /// uncached page, or the cached merge that already ran). Journal rows
    /// are newer than the page, so same-id rows update in place (an edit
    /// that landed after the GET was served wins over the page's copy)
    /// and new rows append in arrival order. A journal row the base
    /// already carries settled (same client id, server id) is skipped —
    /// the page's copy wins. Idempotent: replaying rows the base
    /// already carries changes nothing.
    /// D5: replay an open-GET journal over a fresh base (the uncached
    /// page, or the cached merge that already ran). The journal holds
    /// deltas only — never the pre-request baseline — so replay can
    /// undo nothing and resurrect nothing:
    /// - live deletes drop their row (the page already dropped rows
    ///   the server deleted; this covers rows the page still carries);
    /// - post-start arrivals upsert newest-wins (same-id rows carry
    ///   newer live state than the page's snapshot);
    /// - baseline-row mutations replace in place (position kept);
    /// - reaction patches apply verbatim, including explicit empty
    ///   lists (a cleared emoji reads cleared, not unknown);
    /// - text-only edits for never-seen rows apply when the base
    ///   carries the id, and mark the bubble edited.
    /// Local rows the page can't know yet (pending sends, unseen
    /// settles) always survive; a settled client id means the page's
    /// copy already won.
    public static func replayJournal(
        _ journal: [ChatMessage], edits: [String: String],
        mutations: [String: ChatMessage], deletes: Set<String>,
        reactions: [String: [ReactionCount]], over base: [ChatMessage]
    ) -> [ChatMessage] {
        let baseIDs = Set(base.map(\.id))
        let baseCmids = Set(base.compactMap(\.clientMessageID))
        var out = base.filter { !deletes.contains($0.id) }
        for row in journal {
            if !baseIDs.contains(row.id),
               let c = row.clientMessageID, !c.isEmpty, baseCmids.contains(c) {
                continue
            }
            out = upsert(row, into: out)
        }
        for (id, mutation) in mutations {
            guard let i = out.firstIndex(where: { $0.id == id }) else { continue }
            out[i] = mutation
        }
        for (id, list) in reactions {
            guard let i = out.firstIndex(where: { $0.id == id }) else { continue }
            out[i].reactions = list
        }
        for (id, content) in edits {
            guard !journal.contains(where: { $0.id == id }),
                  !mutations.keys.contains(id),
                  !deletes.contains(id),
                  let i = out.firstIndex(where: { $0.id == id }),
                  out[i].content != content
            else { continue }
            out[i].content = content
            out[i].edited = true
        }
        return out
    }

    /// D5: record one open-GET arrival (realtime row, optimistic send,
    /// echo/confirm settle). No-op unless an open is journaling. Rows
    /// covered by the request-start baseline are post-start mutations
    /// of known rows (merged by id at replay); anything else is a
    /// genuine arrival. Folded by row id and client message id, so the
    /// journal mirrors the latest state per logical row (an echo
    /// settle replaces its pending bubble instead of duplicating it
    /// at replay).
    private func journal(_ row: ChatMessage) {
        guard journalingOpen else { return }
        if journalBaselineIDs.contains(row.id) {
            journalMutations[row.id] = row
            return
        }
        // A settle under a baseline client id carries a NEW server id
        // for a known logical send (an echo/confirm that landed after
        // GET start): it replays as an arrival, folded by client id,
        // so the settled bubble survives even when the page predates it.
        if let i = arrivalJournal.firstIndex(where: { $0.id == row.id }) {
            arrivalJournal[i] = row
            return
        }
        if let c = row.clientMessageID, !c.isEmpty,
           let i = arrivalJournal.firstIndex(where: { $0.clientMessageID == c }) {
            arrivalJournal[i] = row
            return
        }
        arrivalJournal.append(row)
    }

    /// Record one open-GET live delete (peer delete while the first
    /// page is in flight). Rows on screen tombstone now; rows the page
    /// may still carry are dropped at replay. No-op unless journaling.
    private func journalDelete(id: String) {
        guard journalingOpen else { return }
        journalDeletes.insert(id)
        journalMutations.removeValue(forKey: id)
        journalReactions.removeValue(forKey: id)
        pendingJournalEdits.removeValue(forKey: id)
        if let i = arrivalJournal.firstIndex(where: { $0.id == id }) {
            arrivalJournal.remove(at: i)
        }
    }

    /// Record one open-GET live reaction patch (server truth, explicit
    /// empty lists included). Applied verbatim at replay. No-op unless
    /// journaling.
    private func journalReactions(id: String, reactions: [ReactionCount]) {
        guard journalingOpen else { return }
        journalReactions[id] = reactions
    }

    /// End the open-GET journal on every terminal path (page landed,
    /// failed, or superseded): deltas stay applied on screen, the
    /// journal itself is discarded so the next open starts clean.
    private func finalizeJournal() {
        arrivalJournal = []
        journalBaselineIDs = []
        journalMutations = [:]
        journalDeletes = []
        journalReactions = [:]
        pendingJournalEdits = [:]
        journalingOpen = false
    }

    /// End the journal only when it still belongs to `gen` — a stale
    /// completion never clears a newer open's deltas.
    private func finalizeJournalIfMine(_ gen: Int) {
        guard journalGeneration == gen else { return }
        finalizeJournal()
    }
    /// Parked unsent work across a context switch, keyed by account +
    /// chat. `clearThreadState` drops delivery metadata by design; the
    /// park keeps the user's own unsent rows (pending/failed bubbles +
    /// their requests) so returning to the same chat under the same
    /// account restores retry — never another chat, never another
    /// account. Memory-only (a relaunch starts clean); entries land only
    /// for chats that actually had unsent work.
    private struct ParkedSend {
        var rows: [ChatMessage]
        var outgoing: [String: OutgoingSend]
        var failed: Set<String>
    }

    private var parkedSends: [String: ParkedSend] = [:]

    private static func parkKey(account: String?, chat: String) -> String {
        "\(account ?? "")\u{1F}\(chat)"
    }

    /// Park this chat's unsent rows + retry metadata. Callers invoke it
    /// while `chatID`/`accountID` still name the outgoing chat (open
    /// before reassigning, close before nil-ing, switch before the new
    /// account binds).
    public func stashPending() {
        guard let chat = chatID, !chat.isEmpty else { return }
        let local = messages.filter { SendReconcile.isLocalRow($0) || failedIDs.contains($0.id) }
        guard !local.isEmpty || !outgoing.isEmpty || !failedIDs.isEmpty else { return }
        parkedSends[Self.parkKey(account: accountID, chat: chat)] = ParkedSend(
            rows: local, outgoing: outgoing, failed: failedIDs)
    }

    /// Restore this chat's parked unsent rows (same account + chat
    /// only): rows the server settled meanwhile (same id or same client
    /// message id) are skipped, never duplicated. Consumes the entry.
    private func restoreParked() {
        guard let chat = chatID, !chat.isEmpty else { return }
        guard let p = parkedSends.removeValue(forKey: Self.parkKey(account: accountID, chat: chat)) else { return }
        let ids = Set(messages.map(\.id))
        let cmids = Set(messages.compactMap(\.clientMessageID))
        for row in p.rows {
            if ids.contains(row.id) { continue }
            if let c = row.clientMessageID, !c.isEmpty, cmids.contains(c) { continue }
            messages.append(row)
        }
        let have = Set(messages.map(\.id))
        for (k, v) in p.outgoing where have.contains(k) { outgoing[k] = v }
        failedIDs.formUnion(p.failed.intersection(have))
    }

    /// D6: drop per-thread delivery/view metadata on context change
    /// (chat switch, close, account switch). Stale failed/pending rows,
    /// undo/forward state, fades, journals and poll budgets must never
    /// leak into the next thread. Session diagnostics (seek counters,
    /// `lastMissedID`) and generations survive — they are not per-thread.
    /// (Unsent rows themselves survive via `stashPending`/`restoreParked`
    /// when the same chat reopens under the same account.)
    private func clearThreadState() {
        failedIDs = []; deleteFailedIDs = []
        outgoing = [:]
        unseenSentIDs = []
        lastForward = nil
        lastForwardDestName = nil
        deletedDraft = nil
        for (_, t) in fadeTasks { t.cancel() }
        fadeTasks = [:]
        historyEpoch = 0
        arrivalJournal = []
        journalBaselineIDs = []
        journalMutations = [:]
        journalDeletes = []
        journalReactions = [:]
        pendingJournalEdits = [:]
        journalingOpen = false
        journalGeneration = openGeneration
        emptyQuietPolls = 0
        // D7/D8: in-flight mutation claims and optimistic reaction state
        // die with the thread. A changed open (or close, or account
        // switch) must not inherit them, and a late completion finds no
        // claim to act on — so it stays silent instead of rewriting the
        // new thread.
        pendingEdits = [:]; pendingDeletes = [:]; pendingEditBodies = [:]
        ownReacted = [:]
        pendingReactions = [:]
    }

    /// §106: own-send rows the page can't replace yet — local rows
    /// (`pending-`/`sent-`) and confirmed sends not yet seen in a page
    /// (`unseen`: a GET that left before the POST landed must not drop
    /// the just-sent bubble). A row whose id OR client message id is in
    /// the page is the page's (settled): dropped here, the page row wins.
    static func localTail(
        _ rows: ArraySlice<ChatMessage>, notIn page: [ChatMessage], keeping unseen: Set<String>
    ) -> [ChatMessage] {
        let pageIDs = Set(page.map(\.id))
        let pageCmids = Set(page.compactMap(\.clientMessageID))
        // Server rows newer than the page's newest (chat-service ids are
        // arrival ms) arrived after the GET was served — a live push or an
        // echo racing a poll. They stay; the page can't have known them.
        let pageNewest = page.compactMap { Int64($0.id) }.max()
        return rows.filter { m in
            let newer = pageNewest.map { newest in Int64(m.id).map { $0 > newest } ?? false } ?? false
            guard SendReconcile.isLocalRow(m) || unseen.contains(m.id) || newer else { return false }
            if pageIDs.contains(m.id) { return false }
            if let c = m.clientMessageID, pageCmids.contains(c) { return false }
            return true
        }
    }

    /// Snapshot the open chat into `historyCache` (server rows only).
    private func persistHistory() {
        guard !isDemo, didLoad, let cache = historyCache, let id = chatID else { return }
        let rows = messages.filter { !SendReconcile.isLocalRow($0) }
        cache.store(chatID: id, messages: rows, pageToken: pageToken)
    }

    /// Re-fetch the open chat's newest page behind the bubbles on screen
    /// (push resync, reconnect): merged in place, nothing cleared, so
    /// the timeline keeps its rows, scroll and older pages. A failure
    /// keeps the bubbles (`refreshError`, quiet). Nothing on screen yet
    /// falls back to `open`; an open already running is left to land.
    public func refresh(limit: Int32 = 50, quiet: Bool = false) {
        guard !isDemo, let id = chatID else { return }
        // Cursor-chain serialization: an in-flight open owns the newest
        // page (a refresh while loading is redundant); a background poll
        // never races an open/seek/load-more chain — the poll timer
        // retries on its next tick. An explicit loud refresh while older
        // pages page in is allowed: it merges only the newest window and
        // consumes no cursor.
        if loading || (quiet && loadingMore) { return }
        // The in-flight test comes before the empty-chat budget: a
        // skipped poll consumes nothing.
        if quiet {
            guard !pollInFlight else { return }
        }
        if messages.isEmpty {
            if quiet {
                // D5: an empty chat that missed its first push still gets
                // a bounded number of quiet polls (past the bound only a
                // loud refresh/open retry or a realtime push fills it).
                guard emptyQuietPolls < Self.maxEmptyQuietPolls else { return }
                emptyQuietPolls += 1
            } else {
                open(chatID: id, limit: limit)
                return
            }
        } else {
            emptyQuietPolls = 0
        }
        let gen = openGeneration
        let epoch = historyEpoch
        // §106: `quiet` = the open-chat fallback poll. It never publishes
        // `refreshing` (no spinner every few seconds), never shows a
        // failure, and runs one at a time. D5: quiet and loud share one
        // freshness generation — the newest request wins, so an older
        // quiet poll can never overwrite a newer loud refresh — but each
        // flight owns only its own flag.
        if quiet {
            pollInFlight = true
        } else {
            refreshing = true
        }
        refreshGeneration += 1
        let rgen = refreshGeneration
        let hop = coreHop
        Task {
            defer {
                if quiet {
                    self.pollInFlight = false
                    // A quiet poll that superseded the loud flight owns
                    // the spinner now: the loud defer was disowned by the
                    // shared freshness bump, so the newest flight to
                    // finish clears it.
                    if rgen == self.refreshGeneration { self.refreshing = false }
                } else if rgen == self.refreshGeneration {
                    self.refreshing = false
                }
            }
            do {
                let resp = try await Task.blocking(priority: .userInitiated) {
                    try hop.run { try RustCore.messages(chatID: id, limit: limit, profile: hop.accountID) }
                }.value
                guard gen == self.openGeneration, epoch == self.historyEpoch,
                      rgen == self.refreshGeneration else { return }
                let stamped = Self.stampOwnership(resp.messages, ownName: self.ownDisplayName, ownID: self.ownUserID)
                let before = Set(self.messages.map(\.id))
                var next = Self.mergedNewest(stamped, into: self.messages, keeping: self.unseenSentIDs)
                // In-flight optimistic mutations survive the page: a still-
                // claimed edit body or tombstone is newer than the page's
                // copy (the server hasn't confirmed it yet). Failure paths
                // still roll back against these same claims.
                next = self.reapplyPendingMutations(to: next, chatID: id)
                self.noteSeen(stamped)
                let changed = next != self.messages
                if changed { self.messages = next }
                if !self.messages.isEmpty { self.emptyQuietPolls = 0 }
                let arrived = stamped.filter { !before.contains($0.id) }
                if !arrived.isEmpty {
                    Log.send.info("open chat rows arrived n=\(arrived.count, privacy: .public) via=\(quiet ? "poll" : "refresh", privacy: .public)")
                    self.onNewRows?(id, arrived)
                }
                // EFFECTIVE rows to indexing/digest/persistence: the
                // merged list with pending mutations re-applied, never
                // the raw page (it can re-index the pre-edit text).
                if !quiet || changed { self.onHistory?(id, self.messages) }
                if self.refreshError != nil { self.refreshError = nil }
                if !quiet || changed { self.persistHistory() }
            } catch {
                guard gen == self.openGeneration, epoch == self.historyEpoch,
                      rgen == self.refreshGeneration else { return }
                if !quiet { self.refreshError = String(describing: error) }
            }
        }
    }

    /// §106: a quiet poll is in flight (one at a time).
    private var pollInFlight = false
    /// §106: rows a refresh/poll brought that weren't on screen (new
    /// arrivals, settled own sends). AppState updates the chat list row
    /// (preview/order) from them.
    public var onNewRows: ((String, [ChatMessage]) -> Void)?

    private var refreshGeneration = 0

    /// Pure refresh merge: the newest page replaces its own window of
    /// the list (edits and deletes inside it land), rows older than the
    /// page stay, and local rows the server can't know yet (pending
    /// sends) stay at the end. Without overlap (a gap wider than one
    /// page) the loaded rows stay ahead of the page. Empty page = no-op.
    public static func mergedNewest(
        _ page: [ChatMessage], into list: [ChatMessage], keeping unseen: Set<String> = []
    ) -> [ChatMessage] {
        guard let first = page.first else { return list }
        guard let i = list.firstIndex(where: { $0.id == first.id }) else {
            // §106: a local row the page already carries (by client id)
            // must not survive beside its server copy.
            let cmids = Set(page.compactMap(\.clientMessageID))
            let kept = list.filter { !(SendReconcile.isLocalRow($0) && $0.clientMessageID.map(cmids.contains) == true) }
            return prepend(kept, to: page)
        }
        return Array(list[..<i]) + page + localTail(list[i...], notIn: page, keeping: unseen)
    }

    /// Re-run `open` for the current chat (empty-state Try Again).
    /// No-op without a chat, or in demo mode (demo never hits core).
    public func retryOpen(limit: Int32 = 50) {
        guard !isDemo, let id = chatID else { return }
        open(chatID: id, limit: limit)
    }

    /// Close the thread (selection cleared, chat left): drop the id,
    /// bubbles, and pending state. The generation bump cancels in-flight
    /// opens, so stale completions can't repopulate a dead thread.
    /// Unsent rows park (same chat + account reopens restore retry).
    public func close() {
        persistHistory()
        stashPending()
        openGeneration += 1
        chatID = nil
        chatName = nil
        messages = []
        pageToken = nil
        loading = false
        loadingMore = false
        refreshing = false
        refreshError = nil
        error = nil
        didLoad = false
        // D6: failed/pending rows, undo/forward state, fades, journals,
        // poll budgets and D7/D8 mutation claims die with the thread
        // (never leak into the next open) — all inside clearThreadState.
        // The unsent rows themselves were parked above and return only
        // with the same chat under the same account.
        clearThreadState()
        replyTarget = nil
        jumpTargetID = nil
        jumpMissedID = nil
    }

    /// Jump to one bubble in the OPEN chat (om-ja-search; gap-g9
    /// verdict): when the id is already loaded, arm the timeline jump
    /// immediately; otherwise page back (bounded by `seekMaxPages`)
    /// until it loads. Unfound ids arm the miss notice (never a silent
    /// no-op); blank ids and no open chat stay a no-op with no count.
    /// A mid-seek failure surfaces `error` like `loadMore`.
    public func seek(messageID: String, limit: Int32 = 50) {
        let id = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        // Every seek supersedes the armed miss (even a blank no-op).
        jumpMissedID = nil
        guard !id.isEmpty, chatID != nil else { return }
        if messages.contains(where: { $0.id == id }) {
            seekAttempts += 1
            seekLanded += 1
            jumpTargetID = id
            return
        }
        // D6: busy (an open or a page load in flight) is not a miss — a
        // load may still bring the id. Only an exhausted cursor (no older
        // page left) is a definitive miss.
        guard !loading && !loadingMore else { return }
        guard !isDemo, let chat = chatID, pageToken != nil else {
            // Definitive miss: id absent with no older page left.
            seekAttempts += 1
            seekMissed += 1
            jumpMissedID = id
            lastMissedID = id
            return
        }
        loadingMore = true
        error = nil
        let gen = openGeneration
        let epoch = historyEpoch
        let hop = coreHop
        Task {
            var pages = 0
            var lastError: Error?
            // D6: like `loadMore`, a seek dies when the open's fresh page
            // replaces the snapshot under it (epoch) or a new open starts
            // (generation) — older pages from a dead cursor must not land.
            var current: Bool { gen == self.openGeneration && epoch == self.historyEpoch }
            while pages < Self.seekMaxPages, self.pageToken != nil {
                guard let tok = self.pageToken else { break }
                do {
                    let resp = try await Task.blocking(priority: .userInitiated) {
                        try hop.run { try RustCore.messagesPage(chatID: chat, pageToken: tok, limit: limit, profile: hop.accountID) }
                    }.value
                    guard current else { return } // superseded
                    let stamped = Self.stampOwnership(resp.messages, ownName: self.ownDisplayName, ownID: self.ownUserID)
                    self.messages = Self.prepend(stamped, to: self.messages)
                    if let chat = self.chatID { self.onHistory?(chat, stamped) }
                    self.pageToken = resp.page_token
                    pages += 1
                    if self.messages.contains(where: { $0.id == id }) { break }
                } catch {
                    guard current else { return } // superseded
                    lastError = error
                    break
                }
            }
            guard current else { return } // superseded
            self.loadingMore = false
            self.persistHistory()
            self.seekAttempts += 1
            if let e = lastError {
                self.error = String(describing: e)
            } else if self.messages.contains(where: { $0.id == id }) {
                self.seekLanded += 1
                self.jumpTargetID = id
            } else if self.pageToken == nil {
                // A remaining cursor at the page cap is not proof of
                // absence (see the open-chain seek above): no verdict.
                self.seekMissed += 1
                self.jumpMissedID = id
                self.lastMissedID = id
            }
        }
    }

    /// Consume the armed jump (the timeline calls this after scrolling).
    public func clearJumpTarget() {
        jumpTargetID = nil
    }

    /// Dismiss the armed miss notice (the banner ✕ calls this).
    /// Counters and `lastMissedID` keep the session record.
    public func clearJumpMissed() {
        jumpMissedID = nil
    }

    /// Shot hook: surface a canned fetch error in demo mode only.
    /// Live stores ignore it (real errors come from core).
    public func seedDemoError(_ message: String) {
        guard isDemo else { return }
        error = message
    }

    /// Adopt an identity without core (tests, sign-in completion).
    /// A nil stable id fails reaction owner-matching closed (display
    /// names alone never prove ownership).
    public func adoptIdentity(displayName: String, userID: String? = nil) {
        ownDisplayName = displayName
        ownUserID = userID.flatMap { $0.isEmpty ? nil : $0 }
        messages = Self.stampOwnership(messages, ownName: ownDisplayName, ownID: ownUserID)
    }

    /// Drop identity after sign-out; existing bubbles keep their flags.
    public func clearIdentity() {
        ownDisplayName = nil
        ownUserID = nil
    }

    /// Account switch (d1-accounts): drop every row (zero old-account
    /// rows visible), clear paging + transient state, and re-stamp
    /// identity for the new account (empty list stays empty; the next
    /// open stamps with the new name). Cached-first: the caller
    /// re-opens the conversation, which renders the new account's
    /// snapshot without spinners.
    public func resetForAccount(displayName: String?, userID: String? = nil) {
        persistHistory() // into the outgoing account's cache
        openGeneration += 1
        messages = []
        loading = false
        loadingMore = false
        refreshing = false
        refreshError = nil
        error = nil
        didLoad = false
        // D6: the full per-thread reset — failed/pending rows, undo
        // (deletedDraft), forward state (lastForward), fades, journals,
        // poll budgets and D7/D8 mutation claims, not just paging — all
        // inside clearThreadState.
        clearThreadState()
        replyTarget = nil
        jumpTargetID = nil
        jumpMissedID = nil
        lastMissedID = nil
        chatID = nil
        chatName = nil
        pageToken = nil
        ownDisplayName = displayName
        ownUserID = userID.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Pure ownership test: exact sender match, and never on empty names.
    /// An empty own name (or an empty sender) matches nothing — the old
    /// rule equated two empty strings, stamping every nameless row own.
    public static func isOwnSender(_ sender: String, ownName: String?) -> Bool {
        guard let own = ownName, !own.isEmpty, !sender.isEmpty else { return false }
        return sender == own
    }

    /// Pure stable-id ownership test: both sides carry an identity and
    /// the normalized principals agree. Either side missing → nil
    /// (unknown), never a name guess. Display names collide and drift;
    /// a present foreign id always beats a matching name.
    public static func isOwnStableID(senderID: String?, ownID: String?) -> Bool? {
        guard let sid = RosterOwnership.normalized(senderID),
              let own = RosterOwnership.normalized(ownID)
        else { return nil }
        return sid == own
    }

    /// Resolve one row's ownership. A decided stable id wins (a foreign
    /// id on a same-named row reads peer, and a drifted/renamed own row
    /// with a matching id stays own). Identity-less payloads fall back
    /// to the cosmetic name match — display alignment only, never proof
    /// against a present foreign id.
    public static func resolveIsOwn(
        sender: String, senderID: String?, ownName: String?, ownID: String?
    ) -> Bool {
        if let stable = isOwnStableID(senderID: senderID, ownID: ownID) { return stable }
        return isOwnSender(sender, ownName: ownName)
    }

    /// Verified principal for privileged ops (edit/delete): the row's
    /// stable id must agree with the signed-in id when both are known.
    /// Identity-less rows fall back to the stamped flag, which the
    /// display path resolved the same way.
    public static func isVerifiedOwner(_ row: ChatMessage, ownName: String?, ownID: String?) -> Bool {
        if let stable = isOwnStableID(senderID: row.senderID, ownID: ownID) { return stable }
        return row.isOwn
    }

    /// Pure ownership stamp: `isOwn` iff the sender is the own name.
    /// Nil (or empty) name leaves every flag false (matches core's
    /// unsigned state). Pass the stable id when known so drifted own
    /// rows stay own and same-named foreign rows read peer.
    public static func stampOwnership(
        _ list: [ChatMessage], ownName: String?, ownID: String? = nil
    ) -> [ChatMessage] {
        list.map {
            var m = $0
            m.isOwn = Self.resolveIsOwn(sender: m.sender, senderID: m.senderID, ownName: ownName, ownID: ownID)
            return m
        }
    }

    /// True while an older page exists and no load is in flight.
    public var canLoadMore: Bool {
        !isDemo && !loading && !loadingMore && pageToken != nil
    }

    /// Prepend one lazy day-chunk of older history (scroll-top load).
    /// Pages until the oldest message crosses into an earlier calendar
    /// day than the chunk started on (or the cap / end hits); at least
    /// one page is always fetched. Each page applies as it arrives, so
    /// a mid-chunk failure keeps partial progress with the error
    /// surfaced and the token still on the next page — tapping again
    /// retries. No-op without a page token or while a load is in
    /// flight. Explicit taps only: the view no longer auto-fires (the
    /// old onAppear chained the whole thread, because the spinner /
    /// button swap re-triggers it after every page).
    public func loadMore(limit: Int32 = 50) {
        guard canLoadMore, let id = chatID else { return }
        loadingMore = true
        error = nil
        let gen = openGeneration
        let epoch = historyEpoch
        let hop = coreHop
        let startDay = MessageRender.dayKey(messages.first?.timestamp ?? "")
        Task {
            var pages = 0
            var lastError: Error?
            // Superseded: another chat opened, or the open's fresh page
            // replaced the snapshot this page continues (histload race).
            var current: Bool { gen == self.openGeneration && epoch == self.historyEpoch }
            while pages < Self.dayLoadMaxPages, let tok = self.pageToken {
                do {
                    let resp = try await Task.blocking(priority: .userInitiated) {
                        try hop.run { try RustCore.messagesPage(chatID: id, pageToken: tok, limit: limit, profile: hop.accountID) }
                    }.value
                    guard current else { return } // superseded
                    let stamped = Self.stampOwnership(resp.messages, ownName: self.ownDisplayName, ownID: self.ownUserID)
                    self.messages = Self.prepend(stamped, to: self.messages)
                    self.onHistory?(id, stamped)
                    self.pageToken = resp.page_token
                    self.fallbackToken = nil
                    pages += 1
                    if Self.dayChunkDone(startDayKey: startDay, messages: self.messages) { break }
                } catch {
                    guard current else { return } // superseded
                    // A stale snapshot cursor retries once from the
                    // fresh-page cursor (dedupe drops the overlap).
                    if let fb = self.fallbackToken, fb != tok {
                        self.fallbackToken = nil
                        self.pageToken = fb
                        continue
                    }
                    lastError = error
                    break
                }
            }
            guard current else { return } // superseded
            self.loadingMore = false
            if let e = lastError { self.error = String(describing: e) }
            self.persistHistory()
        }
    }

    /// Pure prepend: older page first, existing ids win on overlap.
    /// Duplicates inside the page itself collapse too (first wins): an
    /// in-page repeat must not survive beside its twin.
    public static func prepend(_ older: [ChatMessage], to list: [ChatMessage]) -> [ChatMessage] {
        var seen = Set(list.map(\.id))
        var out: [ChatMessage] = []
        out.reserveCapacity(older.count)
        for m in older where seen.insert(m.id).inserted {
            out.append(m)
        }
        return out + list
    }

    /// View helper: open once when the host set chatID but never loaded.
    public func openIfNeeded(limit: Int32 = 50) {
        guard !isDemo, !loading, !didLoad, let id = chatID else { return }
        open(chatID: id, limit: limit)
    }

    /// Realtime feed: upsert by id (new appends, known edits in place).
    /// Stamps `isOwn` against the known identity first, unless
    /// `keepOwnership` preserves the sender's stamp (e1-popout send
    /// mirroring — the other window may not know our identity yet).
    public func ingest(_ message: ChatMessage, keepOwnership: Bool = false) {
        var m = message
        if !keepOwnership {
            m.isOwn = Self.resolveIsOwn(sender: m.sender, senderID: m.senderID, ownName: ownDisplayName, ownID: ownUserID)
        }
        messages = Self.upsert(m, into: messages)
        journal(m) // D5: an open GET in flight must replay this arrival
    }

    /// Realtime edit carrying only new text. Marks the bubble edited;
    /// when the row is not on screen (an open GET is still in flight)
    /// the text waits in the arrival journal for the fresh-page merge.
    public func ingestEdited(id: String, content: String) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else {
            if journalingOpen { pendingJournalEdits[id] = content } // D5
            return
        }
        guard messages[i].content != content else { return }
        messages[i].content = content
        messages[i].edited = true
        journal(messages[i]) // D5
    }

    /// Realtime feed: typed event → upsert by id (edits collapse onto
    /// the edited id, so bubbles update in place; unknown edit ids
    /// append, so nothing is lost). Callers filter by chat first via
    /// `RealtimeMessage.isFor(chatID:)`. Counts ride along: events
    /// carrying `reactions` patch the bubble's counts; reaction-only
    /// events (empty text) patch counts without touching the bubble.
    public func ingest(realtime message: RealtimeMessage) {
        let targetID: String
        if message.isEdit, let edited = message.editedID {
            targetID = edited
        } else {
            targetID = message.msgId
        }
        if message.text.isEmpty, let r = message.reactions {
            applyReactions(id: targetID, reactions: r)
            return
        }
        if !message.isEdit {
            var echo = message.asChatMessage
            echo.isOwn = Self.resolveIsOwn(sender: echo.sender, senderID: echo.senderID, ownName: ownDisplayName, ownID: ownUserID)
            if reconcileEcho(echo) {
                if let r = message.reactions { applyReactions(id: targetID, reactions: r) }
                return
            }
        }
        ingest(message.asChatMessage)
        if let r = message.reactions {
            applyReactions(id: targetID, reactions: r)
        }
    }

    /// Demo mode: show canned messages for a chat (offline, no core).
    /// `failed` pre-marks bubbles failed (rich demo's failed own send).
    public func showDemo(
        chatID: String, chatName: String, messages: [ChatMessage],
        failed: Set<String> = []
    ) {
        // Demo entry invalidates prior live work: the generation bump
        // orphans every in-flight open/refresh/edit/delete/forward/react
        // completion (each finds no claim and stays silent), and the
        // thread reset drops failed rows, drafts, fades, poll budgets
        // and mutation claims so none leak into the demo thread.
        openGeneration += 1
        clearThreadState()
        pollInFlight = false
        refreshing = false
        refreshError = nil
        loadingMore = false
        self.chatID = chatID
        self.chatName = chatName
        self.messages = messages
        failedIDs = failed
        replyTarget = nil
        jumpTargetID = nil
        jumpMissedID = nil
        isDemo = true
        loading = false
        error = nil
        didLoad = true
        onHistory?(chatID, messages)
    }

    /// Arm a quote reply to `message` (bubble Reply action / shot hook).
    /// Unknown ids still arm (the quote block carries the attribution),
    /// but the bubble quote preview needs the parent in `messages`.
    public func beginReply(to message: ChatMessage) {
        replyTarget = message
    }

    /// Disarm the pending reply (chip ✕ / after send / chat switch).
    public func cancelReply() {
        replyTarget = nil
    }

    /// Parent bubble for a reply's `reply_to` id, if still in history.
    /// Nil id or evicted parent → nil (caller shows the fallback quote).
    public func quotedParent(for message: ChatMessage) -> ChatMessage? {
        guard let parentID = message.reply_to else { return nil }
        return messages.first(where: { $0.id == parentID })
    }

    /// Indexed quote lookup (om-s6-renderparse): same answer as the
    /// linear scan, O(1) against a body-eval `MessageIndex`.
    public func quotedParent(for message: ChatMessage, in index: MessageIndex) -> ChatMessage? {
        guard let parentID = message.reply_to else { return nil }
        return index.byID[parentID]
    }

    /// Resolvable quote-link target (om-lt2-quotelink): the parent id
    /// when it is still in history, else nil (plain bubbles, blank
    /// ids, and evicted parents never link; the bubble fallback covers
    /// the last case).
    public func quoteJumpID(for message: ChatMessage, in index: MessageIndex) -> String? {
        guard let parentID = message.reply_to?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parentID.isEmpty, index.byID[parentID] != nil
        else { return nil }
        return parentID
    }

    /// One-line quote preview: collapsed whitespace, 120 chars + `…`.
    /// Pure so the bubble, chip, and tests share it. Non-positive bounds
    /// yield no preview (a negative offset would trap).
    public static func quotePreview(_ text: String, max: Int = 120) -> String {
        guard max > 0 else { return "" }
        let oneLine = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard oneLine.count > max else { return oneLine }
        let end = oneLine.index(oneLine.startIndex, offsetBy: max)
        return "\(oneLine[..<end])…"
    }

    /// Post via core; appends an optimistic own-bubble immediately.
    /// Demo mode appends locally without touching core.
    /// With `replyTarget` armed, posts through the reply path (quote
    /// block) and disarms; the optimistic bubble already shows the quote.
    /// Core failure marks the bubble failed (per-message state + retry).
    public func send(text: String, importance: MessageImportance = .normal, subject: String = "",
                     mentions: [WireMentionRef] = []) {
        // Top10-code: line endings normalized, interior bytes (indent)
        // verbatim — pasted code survives the send path exactly.
        let body = CodeBlocks.sendBody(for: text)
        guard !body.isEmpty else { return }
        let parent = replyTarget
        replyTarget = nil
        // core-a: channel replies join the thread chain (reply_to = the
        // root, matching the wire parent core mines on read); chats keep
        // the quote-reply path (reply_to = the quoted bubble).
        let route = parent.map { Self.replyRoute(chatID: chatID, parent: $0) }
        let replyTo = route?.linkID
        if isDemo {
            let bubble = ChatMessage(
                id: "demo-local-\(messages.count + 1)",
                sender: "Me", timestamp: Self.nowISO(), content: body, isOwn: true,
                reply_to: replyTo, senderID: self.ownUserID)
            messages.append(bubble)
            onLocalSend?(bubble)
            return
        }
        guard let id = chatID else { return }
        // §106: the client message id is the idempotency key for this
        // logical send (every retry reuses it; the echo carries it).
        let cmid = SendReconcile.newClientMessageID()
        let pendingID = SendReconcile.pendingID(for: cmid)
        let bubble = ChatMessage(
            id: pendingID,
            sender: "Me", timestamp: Self.nowISO(), content: body, isOwn: true,
            reply_to: replyTo, clientMessageID: cmid, senderID: self.ownUserID)
        messages.append(bubble)
        onLocalSend?(bubble)
        journal(bubble) // D5
        let wireRoute: OutgoingSend.Route
        switch route {
        case .thread(let rootID)?:
            wireRoute = .thread(rootID: rootID)
        default:
            if let p = parent {
                wireRoute = .reply(parentID: p.id, parentSender: p.sender, parentText: p.content)
            } else {
                wireRoute = .plain
            }
        }
        let request = OutgoingSend(chatID: id, text: body, route: wireRoute, clientMessageID: cmid,
                                   importance: importance, subject: subject, mentions: mentions)
        outgoing[pendingID] = request
        deliver(localID: pendingID, request: request, verifyFirst: false)
    }

    /// Post a Praise card (badge + recipient + note) via the praise wire
    /// route. Always a plain (top-level) post: an armed reply is dropped
    /// with it. The optimistic bubble carries the card envelope as its
    /// raw payload, so the timeline renders it immediately; core failure
    /// marks the bubble failed like any own send.
    public func sendPraise(badge: PraiseBadge, recipient: String, note: String) {
        let who = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !who.isEmpty else { return }
        replyTarget = nil
        let sender = ownDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let senderName = sender.isEmpty ? "You" : sender
        let attachmentID = UUID().uuidString
        let raw = PraiseCard.envelopeJSON(badge: badge, recipient: who, note: note,
                                               sender: senderName, attachmentID: attachmentID)
        if isDemo {
            let bubble = ChatMessage(
                id: "demo-local-\(messages.count + 1)",
                sender: "Me", timestamp: Self.nowISO(), content: "",
                isOwn: true, raw: raw)
            messages.append(bubble)
            onLocalSend?(bubble)
            return
        }
        guard let id = chatID else { return }
        let cmid = SendReconcile.newClientMessageID()
        let pendingID = SendReconcile.pendingID(for: cmid)
        let bubble = ChatMessage(
            id: pendingID,
            sender: "Me", timestamp: Self.nowISO(), content: "",
            isOwn: true, raw: raw, clientMessageID: cmid, senderID: self.ownUserID)
        messages.append(bubble)
        onLocalSend?(bubble)
        journal(bubble) // D5
        let request = OutgoingSend(chatID: id, text: "Praise for \(who)",
                                   route: .praise(badge: badge.wireToken, recipient: who,
                                                  note: note, sender: senderName),
                                   clientMessageID: cmid)
        outgoing[pendingID] = request
        deliver(localID: pendingID, request: request, verifyFirst: false)
    }

    /// Post a Loop component (E1 embed of an existing component URL).
    /// Always a plain (top-level) post: an armed reply is dropped
    /// with it. The optimistic bubble carries the cards JSON, so the
    /// timeline renders the component immediately; core failure marks
    /// the bubble failed like any own send. The composer gates this
    /// on LoopGate (live) or demo mode — never call it gated-off.
    /// Dispatch also boundary-validates the link itself: blank,
    /// overlong, and non-https/userinfo links never post.
    public func sendLoop(componentURL: String, text: String) {
        let url = componentURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, url.utf8.count <= LoopComponent.maxURLBytes,
              let parts = URLComponents(string: url),
              parts.scheme?.lowercased() == "https",
              parts.host?.isEmpty == false, parts.user == nil
        else { return }
        replyTarget = nil
        let cards = LoopComponent.cardsJSON(componentURL: url)
        if isDemo {
            let bubble = ChatMessage(
                id: "demo-local-\(messages.count + 1)",
                sender: "Me", timestamp: Self.nowISO(), content: text,
                isOwn: true, loopCards: cards)
            messages.append(bubble)
            onLocalSend?(bubble)
            return
        }
        guard let id = chatID else { return }
        let cmid = SendReconcile.newClientMessageID()
        let pendingID = SendReconcile.pendingID(for: cmid)
        let bubble = ChatMessage(
            id: pendingID,
            sender: "Me", timestamp: Self.nowISO(), content: text,
            isOwn: true, clientMessageID: cmid, loopCards: cards, senderID: self.ownUserID)
        messages.append(bubble)
        onLocalSend?(bubble)
        journal(bubble) // D5
        let request = OutgoingSend(chatID: id, text: text,
                                   route: .loopComponent(componentURL: url, text: text),
                                   clientMessageID: cmid)
        outgoing[pendingID] = request
        deliver(localID: pendingID, request: request, verifyFirst: false)
    }

    /// Post a sticker: optimistic "[Sticker: label]" bubble, then the AMS
    /// upload + sticker message through the normal §106 settle path, so
    /// Retry reuses the client message id and the server echo settles the
    /// bubble in place. Blank labels become "Sticker" on the wire.
    public func sendSticker(pngPath: String, label: String) {
        let clean = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = clean.isEmpty ? "Sticker" : clean
        guard let id = chatID, !isDemo else { return }
        let cmid = SendReconcile.newClientMessageID()
        let pendingID = SendReconcile.pendingID(for: cmid)
        let bubble = ChatMessage(
            id: pendingID,
            sender: "Me", timestamp: Self.nowISO(), content: "[Sticker: \(name)]", isOwn: true,
            clientMessageID: cmid, senderID: self.ownUserID)
        messages.append(bubble)
        onLocalSend?(bubble)
        journal(bubble) // D5
        let request = OutgoingSend(chatID: id, text: bubble.content, clientMessageID: cmid,
                                   sticker: StickerSendRef(pngPath: pngPath, label: name))
        outgoing[pendingID] = request
        deliver(localID: pendingID, request: request, verifyFirst: false)
    }

    // MARK: - Send reconcile (§106)

    /// Send wire (tests inject a fake; `--send-timeout-shim` wraps it).
    public var sendTransport: SendTransport = .live
    /// In-flight or failed own sends by local row id (Retry re-uses the
    /// request, so the client message id never changes).
    private var outgoing: [String: OutgoingSend] = [:]
    /// Server ids of confirmed own sends no page has carried yet: page
    /// merges keep them (a GET that left before the POST landed must not
    /// drop the bubble). Cleared as pages/echoes carry them.
    private(set) var unseenSentIDs: Set<String> = []
    /// D5: arrivals (realtime rows, optimistic sends, echo settles) that
    /// land while an open's GET is in flight. The fresh page predates
    /// them, so the uncached assign replays the journal over the page
    /// instead of dropping them. Deltas only: rows first observed after
    /// the GET started (never the pre-request baseline — replaying the
    /// baseline over the fresh page would undo server edits, resurrect
    /// deletes, and append old rows after new ones).
    private var arrivalJournal: [ChatMessage] = []
    /// Row ids (and client message ids) on screen when the GET started:
    /// the baseline. Journaled rows covered by it are post-start
    /// mutations of known rows, not new arrivals — they merge by id.
    private var journalBaselineIDs: Set<String> = []
    /// Latest live state for baseline rows touched after GET start
    /// (full-row replacements applied over the merged list; the page
    /// never overwrites a newer live mutation).
    private var journalMutations: [String: ChatMessage] = [:]
    /// Ids deleted live while the GET was in flight (peer deletes via
    /// ingestDeleted). Applied over the merged list; rows the page
    /// already drops need nothing.
    private var journalDeletes: Set<String> = []
    /// Live reaction patches by id while the GET was in flight (server
    /// truth, explicit empty lists included). Applied over the merged
    /// list so the page never overwrites newer counts.
    private var journalReactions: [String: [ReactionCount]] = [:]
    /// D5: text-only edits for rows that were not on screen (nothing to
    /// apply in place). Applied to the merged list when the row is in
    /// it; dropped otherwise (its row predates the fresh window and a
    /// later page carries the edited text).
    private var pendingJournalEdits: [String: String] = [:]
    /// D5: an open's GET is in flight — ingest/send paths journal.
    /// Off once the first page lands (older-page chaining prepends, so
    /// late arrivals there are never overwritten).
    private var journalingOpen = false
    /// The open generation that owns the current journal. Finalize and
    /// superseded-return paths only touch the journal when it is still
    /// theirs — a stale completion never clears a newer open's deltas.
    private var journalGeneration = 0
    /// D5: consecutive quiet polls that found an empty chat. An empty
    /// chat is re-polled quietly only up to `maxEmptyQuietPolls` — past
    /// that only a loud refresh/open retry or a realtime push fills it.
    private var emptyQuietPolls = 0
    /// D5: bound on consecutive empty-chat quiet polls (see above).
    public nonisolated static let maxEmptyQuietPolls = 3
    /// Settle tap: (chatID, settled row, via) once an own send settles.
    /// AppState refreshes the chat list preview/order from it.
    public var onSendSettled: ((String, ChatMessage) -> Void)?
    /// ID-settlement tap: (chatID, localID, serverID) when a local row
    /// settles under its server id (POST confirm or echo). Poll and saved
    /// stores adopt votes/saves across the rename (never a second row).
    public var onMessageIDSettled: ((String, String, String) -> Void)?
    /// Discard tap (pop-out full-lifecycle mirror): fired with the
    /// discarded row's client message id when `discardFailed` drops it,
    /// so the peer window removes the same bubble instead of keeping a
    /// failed copy the user deleted elsewhere.
    public var onSendDiscarded: ((String) -> Void)?

    /// Run one delivery attempt off-main and settle the bubble on-main.
    private func deliver(localID: String, request: OutgoingSend, verifyFirst: Bool) {
        let hop = coreHop
        let transport = sendTransport
        let started = DispatchTime.now().uptimeNanoseconds
        Log.send.info("send start retry=\(verifyFirst, privacy: .public)")
        Task {
            let outcome = await Task.blocking {
                SendPipeline.run(
                    request,
                    transport: SendTransport(
                        post: { r in try hop.run { try transport.post(r) } },
                        find: { c, m in try hop.run { try transport.find(c, m) } }),
                    verifyFirst: verifyFirst)
            }.value
            self.settle(localID: localID, request: request, outcome: outcome, started: started)
        }
    }

    private func settle(localID: String, request: OutgoingSend, outcome: SendOutcome, started: UInt64) {
        let ms = Log.ms(since: started)
        switch outcome {
        case .sent(let serverID, let row, let via):
            outgoing.removeValue(forKey: localID)
            failedIDs.remove(localID)
            Log.send.info("send settled via=\(via.rawValue, privacy: .public) ms=\(ms, privacy: .public) named=\(serverID != nil, privacy: .public)")
            confirmSent(
                localID: localID, cmid: request.clientMessageID, serverID: serverID, row: row,
                request: request)
        case .failed(let err):
            Log.send.error("send failed after verify ms=\(ms, privacy: .public)")
            // An echo may have settled the row meanwhile — only a row
            // still local can fail.
            guard messages.contains(where: { $0.id == localID }) else {
                outgoing.removeValue(forKey: localID)
                return
            }
            noteSendFailed(id: localID)
            error = "send failed: \(err)"
        case .unknown(let err):
            // D4: the post AND the verify read failed — the send may have
            // landed. The bubble still offers Retry, and the retry
            // verifies first on the same key (never a blind re-post); a
            // late echo settles the row meanwhile.
            Log.send.error("send status unknown after verify ms=\(ms, privacy: .public)")
            guard messages.contains(where: { $0.id == localID }) else {
                outgoing.removeValue(forKey: localID)
                return
            }
            noteSendFailed(id: localID)
            error = "send status unknown: \(err)"
        }
    }

    /// The local row becomes the server message (in place). No-op when
    /// an echo/page already settled it. Without a server row, the local
    /// row is copied (id + sender settled, everything else kept) — never
    /// reconstructed field-by-field, so cards survive confirmation. The
    /// survive confirmation.
    private func confirmSent(
        localID: String, cmid: String, serverID: String?, row: ChatMessage?,
        request: OutgoingSend
    ) {
        guard let local = messages.first(where: { $0.id == localID }) else { return }
        var settled: ChatMessage
        if var r = row {
            r.isOwn = true
            if r.senderID == nil { r.senderID = local.senderID ?? ownUserID }
            settled = r
        } else {
            // Full copy of the local row (only id/sender settle): every
            // other field rides along, so cards survive confirmation.
            // The composer levels travel on the request (the bubble never
            // carries them), so they fill in here rather than dropping.
            settled = ChatMessage(
                id: serverID ?? SendReconcile.settledID(for: cmid),
                sender: ownDisplayName ?? local.sender, timestamp: local.timestamp,
                content: local.content, isOwn: true, raw: local.raw,
                edited: local.edited, reactions: local.reactions,
                reply_to: local.reply_to, deleted: local.deleted,
                clientMessageID: cmid, importance: local.importance,
                subject: local.subject, mentionEntities: local.mentionEntities,
                loopCards: local.loopCards, senderID: local.senderID ?? ownUserID)
            if settled.importance == nil {
                let wire = request.importance.wireValue
                settled.importance = wire.isEmpty ? nil : wire
            }
            if settled.subject == nil || settled.subject?.isEmpty == true {
                settled.subject = request.subject.isEmpty ? nil : request.subject
            }
        }
        if settled.clientMessageID == nil { settled.clientMessageID = cmid }
        if !SendReconcile.isLocalRow(settled) { unseenSentIDs.insert(settled.id) }
        let next = SendReconcile.replacing(localID, with: settled, in: messages)
        if next != messages { messages = next }
        journal(settled) // D5: an in-flight open GET must replay this settle
        if let chat = chatID {
            onSendSettled?(chat, settled)
            if settled.id != localID {
                onMessageIDSettled?(chat, localID, settled.id)
            }
        }
    }

    /// Pages that carry confirmed sends end their `unseen` hold.
    private func noteSeen(_ page: [ChatMessage]) {
        guard !unseenSentIDs.isEmpty else { return }
        unseenSentIDs.subtract(page.map(\.id))
    }

    /// §106 echo: a pushed/polled server row carrying the client id of a
    /// row on screen (pending, failed, `sent-`, or confirmed) settles that
    /// row in place — never a second bubble, never an "edited" mark.
    /// Returns false when no row carries the id (normal upsert path).
    @discardableResult
    func reconcileEcho(_ incoming: ChatMessage) -> Bool {
        guard let cmid = incoming.clientMessageID, !cmid.isEmpty,
              let local = messages.first(where: { $0.clientMessageID == cmid })
        else { return false }
        // Ownership agreement: at least one side must establish own.
        // A peer row met by a peer echo settles nothing — it takes the
        // normal upsert path instead of being promoted to own. (Local
        // rows read "Me" until identity resolves, so either side's own
        // claim suffices; neither claiming own means not our send.)
        guard local.isOwn || incoming.isOwn else { return false }
        var row = incoming
        row.isOwn = local.isOwn || row.isOwn
        row.reactions = row.reactions.isEmpty ? local.reactions : row.reactions
        if local.id == row.id {
            // Already settled with this id: refresh content quietly.
            guard let i = messages.firstIndex(where: { $0.id == row.id }) else { return true }
            row.edited = messages[i].edited
            if messages[i] != row { messages[i] = row }
        } else {
            let next = SendReconcile.replacing(local.id, with: row, in: messages)
            let renamed = next != messages
            if renamed { messages = next }
            if renamed, let chat = chatID { onMessageIDSettled?(chat, local.id, row.id) }
        }
        if outgoing.removeValue(forKey: local.id) != nil || failedIDs.contains(local.id) {
            Log.send.info("send settled via=echo")
        }
        failedIDs.remove(local.id)
        unseenSentIDs.remove(row.id)
        if let i = messages.firstIndex(where: { $0.id == row.id }) { journal(messages[i]) } // D5
        return true
    }

    /// Last forward from this store (om-msgactions). Set in demo mode
    /// synchronously; in live mode on send success. Powers tests + shots.
    @Published public private(set) var lastForward: MessageActions.ForwardRecord?
    /// Destination chat of the last forward (demo preview + tests).
    @Published public private(set) var lastForwardDestName: String?

    /// Forward one bubble's text to another chat (om-msgactions,
    /// om-copyforward). Reuses the plain send path (no new FFI): the
    /// posted body carries a forwarded-attribution header naming the
    /// original sender, and the destination bubble stamps its own
    /// sender/time. Demo mode records without touching core. Empty
    /// destination or empty payload text is a no-op.
    public func forward(_ message: ChatMessage, toChatID destChatID: String, destName: String? = nil) {
        let dest = destChatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dest.isEmpty else { return }
        // Guard on the payload text, not the attributed body: the
        // header alone must never send (image-only bubbles stay a no-op).
        let text = MessageActions.copyText(for: message)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let body = MessageActions.forwardBody(for: message)
        if isDemo {
            lastForward = MessageActions.ForwardRecord(messageID: message.id, destChatID: dest, body: body)
            lastForwardDestName = destName
            return
        }
        let hop = coreHop
        let gen = openGeneration
        let acct = accountID
        Task {
            do {
                _ = try await Task.blocking {
                    // §106: idempotent + verified (a lost answer never
                    // turns into a second forwarded copy).
                    try hop.run { try SendPipeline.postVerified(chatID: dest, text: body) }
                }.value
                // A chat/account switch (or reopened list) owns nothing:
                // the old forward must not repopulate the new session.
                guard gen == self.openGeneration, self.accountID == acct else { return }
                self.lastForward = MessageActions.ForwardRecord(messageID: message.id, destChatID: dest, body: body)
                self.lastForwardDestName = destName
            } catch {
                guard gen == self.openGeneration, self.accountID == acct else { return }
                self.error = "forward failed: \(error)"
            }
        }
    }

    /// Test seam (§106): a live-mode store on `chatID` with rows already
    /// on screen — no core call (tests inject `sendTransport`).
    /// Rows stamp against `ownName`, so fixtures with the owner's sender
    /// read as own rows (matching the live open path).
    func attachLiveForTesting(chatID: String, messages: [ChatMessage] = [], ownName: String? = nil, ownID: String? = nil) {
        self.chatID = chatID
        ownDisplayName = ownName
        ownUserID = ownID.flatMap { $0.isEmpty ? nil : $0 }
        self.messages = Self.stampOwnership(messages, ownName: ownName, ownID: ownUserID)
        isDemo = false
        didLoad = true
        loading = false
    }

    /// Record a failed optimistic send (test seam + retry bookkeeping).
    func noteSendFailed(id: String) {
        failedIDs.insert(id)
    }

    /// Drop a failed own send locally (it never reached the server):
    /// the bubble and its failed flag go; no core call. Other ids are a
    /// no-op. Returns the dropped bubble's text (Retry re-sends it).
    @discardableResult
    public func discardFailed(id: String) -> String? {
        guard failedIDs.contains(id), let i = messages.firstIndex(where: { $0.id == id }) else { return nil }
        let text = messages[i].content
        let cmid = messages[i].clientMessageID
        failedIDs.remove(id)
        outgoing.removeValue(forKey: id)
        messages.remove(at: i)
        if let cmid, !cmid.isEmpty { onSendDiscarded?(cmid) }
        return text
    }

    /// Peer-side discard (pop-out mirror): remove the row carrying
    /// `cmid` when it is still an unsettled local row or a flagged
    /// failure. A settled/confirmed row never matches: it stays.
    func discardEcho(clientMessageID cmid: String) {
        guard !cmid.isEmpty,
              let i = messages.firstIndex(where: { $0.clientMessageID == cmid }),
              failedIDs.contains(messages[i].id) || SendReconcile.isLocalRow(messages[i])
        else { return }
        let id = messages[i].id
        failedIDs.remove(id)
        outgoing.removeValue(forKey: id)
        messages.remove(at: i)
    }

    /// Retry a failed send: clears the flag, re-posts the bubble's text.
    /// No-op for unknown ids. Returns the text re-sent, if any.
    @discardableResult
    public func retry(id: String) -> String? {
        guard failedIDs.contains(id),
              let msg = messages.first(where: { $0.id == id })
        else { return nil }
        failedIDs.remove(id)
        // §106: same bubble, same client message id; verify first (a copy
        // that landed late settles without a second post).
        if let request = outgoing[id] {
            deliver(localID: id, request: request, verifyFirst: true)
            return msg.content
        }
        // No request on record (demo / restored row): plain re-send.
        messages.removeAll { $0.id == id }
        send(text: msg.content)
        return msg.content
    }

    // MARK: - Reactions (om-reactions, extended om-react-polish)

    /// Quick-reaction emoji in canonical order (mirrors core
    /// REACTION_EMOJI): the six with a verified Teams reaction type.
    /// The more-picker's extended catalog ALSO sends live now
    /// (fid-lists D20): the client never pre-judges — the core/server
    /// verdict lands via the normal failure path (revert + verbatim
    /// "react failed" detail), never a made-up "isn't a Teams
    /// reaction" refusal.
    public nonisolated static let reactionEmojis = ["👍", "❤️", "😂", "😮", "😢", "😠"]

    /// UI acceptance: any single grapheme cluster (covers the catalog,
    /// flags, and modifier sequences, which all count as one Character).
    /// Empty and multi-character strings are rejected.
    public static func isReactable(_ emoji: String) -> Bool {
        emoji.count == 1
    }

    /// Whether the signed-in owner holds `emoji` on a bubble (D8): the
    /// session's own optimistic state first (server lists may be partial
    /// or not yet carry our add), else a stable-id match against the
    /// wire's reactor list. Never a display-name guess, and never "any
    /// peer holds it" — a peer-only heart reads absent, so the first
    /// local click adds instead of removing a stranger's reaction.
    public func hasOwnReaction(messageID: String, emoji: String) -> Bool {
        if let held = ownReacted[messageID] { return held.contains(emoji) }
        guard let own = RosterOwnership.normalized(ownUserID),
              let bucket = messages.first(where: { $0.id == messageID })?
                .reactions.first(where: { $0.emoji == emoji })
        else { return false }
        return bucket.reactors.contains { RosterOwnership.normalized($0.id) == own }
    }

    /// Emojis the owner holds in a server list, by stable id (D8).
    /// Unknown owner → none (fail closed, never name-matched).
    public static func ownerEmojis(in list: [ReactionCount], ownID: String?) -> Set<String> {
        guard let own = RosterOwnership.normalized(ownID) else { return [] }
        var out = Set<String>()
        for bucket in list
        where bucket.reactors.contains(where: { RosterOwnership.normalized($0.id) == own }) {
            out.insert(bucket.emoji)
        }
        return out
    }

    /// Toggle one emoji on a bubble: mine → remove, otherwise → add.
    /// Optimistic (counts move now); demo mode stays local; live mode
    /// reverts on core failure. Unknown ids and non-emoji are a no-op.
    public func toggleReaction(messageID: String, emoji: String) {
        guard messages.contains(where: { $0.id == messageID }) else { return }
        guard Self.isReactable(emoji) else { return }
        if hasOwnReaction(messageID: messageID, emoji: emoji) {
            removeReaction(messageID: messageID, emoji: emoji)
        } else {
            react(messageID: messageID, emoji: emoji)
        }
    }

    /// Add one emoji reaction (optimistic). Unknown ids and non-emoji
    /// are a no-op. ANY single-grapheme emoji attempts the live send
    /// (fid-lists D20: Teams supports 800+); the client no longer
    /// pre-refuses extended emoji. A core/server rejection reverts the
    /// optimistic add and surfaces the verdict verbatim ("react
    /// failed: …") — server-truthful, never a client-invented limit.
    /// A11: where reacted emoji land. Live (nil) = the default
    /// account's standard recents; the demo AppState injects a sink
    /// writing to the in-memory demo defaults instead.
    public var recentsRecorder: ((String) -> Void)?

    public func react(messageID: String, emoji: String) {
        guard let i = messages.firstIndex(where: { $0.id == messageID }) else { return }
        guard Self.isReactable(emoji) else { return }
        let before = messages[i].reactions
        messages[i].reactions = Self.withReactionAdded(before, emoji: emoji)
        // Seed the session hold from the server list this add took over:
        // a first local add must not mask other emoji the server already
        // holds for us (a partial list seeds only what it names — the
        // patch path keeps the rest).
        let heldBefore = ownReacted[messageID]
        ownReacted[messageID, default: Self.ownerEmojis(in: before, ownID: ownUserID)].insert(emoji)
        // A11: the demo check comes first — a demo react must never
        // touch the default account's real recents.
        if isDemo {
            recentsRecorder?(emoji)
            return
        }
        if let record = recentsRecorder {
            record(emoji)
        } else {
            ReactionRecents.record(emoji)
        }
        guard let id = chatID else { return }
        let token = UUID()
        pendingReactions[messageID, default: [:]][emoji] = PendingReaction(
            token: token, added: true, chatID: id, accountID: accountID,
            generation: openGeneration, heldBefore: heldBefore)
        let hop = coreHop
        Task {
            do {
                _ = try await Task.blocking {
                    try hop.run { try RustCore.react(chatID: id, messageID: messageID, emoji: emoji) }
                }.value
                if self.pendingReactions[messageID]?[emoji]?.token == token,
                   var ops = self.pendingReactions[messageID] {
                    ops.removeValue(forKey: emoji)
                    self.pendingReactions[messageID] = ops
                }
            } catch {
                // Only the current attempt on the current thread reverts:
                // a superseding toggle, a server patch, or a chat/account
                // switch owns the row now.
                guard let op = self.pendingReactions[messageID]?[emoji], op.token == token,
                      op.generation == self.openGeneration,
                      self.chatID == op.chatID, self.accountID == op.accountID
                else { return }
                if var ops = self.pendingReactions[messageID] {
                    ops.removeValue(forKey: emoji)
                    self.pendingReactions[messageID] = ops
                }
                self.revertReaction(
                    messageID: messageID, emoji: emoji, added: true, before: before,
                    heldBefore: op.heldBefore)
                self.error = "react failed: \(error)"
            }
        }
    }

    /// Edit an own bubble via core; optimistic in-place update, rollback on
    /// failure. Demo mode edits locally. Unknown id / empty text are no-ops.
    /// Live mode edits only own, editable server rows: foreign, tombstoned,
    /// and still-pending (local-only) rows never reach core.
    public func edit(messageID: String, text: String) {
        let body = CodeBlocks.sendBody(for: text)
        guard !body.isEmpty else { return }
        guard let i = messages.firstIndex(where: { $0.id == messageID }) else { return }
        guard messages[i].content != body else { return }
        if isDemo {
            messages = Self.applyingEdit(id: messageID, content: body, to: messages)
            return
        }
        let row = messages[i]
        guard Self.isVerifiedOwner(row, ownName: ownDisplayName, ownID: ownUserID),
              !row.deleted, !SendReconcile.isLocalRow(row)
        else { return }
        guard let id = chatID else { return }
        let old = row.content
        let wasEdited = row.edited
        let token = UUID()
        pendingEdits[messageID] = PendingMutation(
            token: token, chatID: id, accountID: accountID, generation: openGeneration)
        pendingEditBodies[messageID] = body
        messages = Self.applyingEdit(id: messageID, content: body, to: messages)
        let hop = coreHop
        Task {
            do {
                _ = try await Task.blocking {
                    try hop.run { try RustCore.edit(chatID: id, messageID: messageID, text: body) }
                }.value
                if self.pendingEdits[messageID]?.token == token {
                    self.pendingEdits.removeValue(forKey: messageID)
                    self.pendingEditBodies.removeValue(forKey: messageID)
                }
            } catch {
                // Currency first: a superseded attempt (newer edit, a
                // chat/account switch, a reopened list) owns nothing, so
                // it stays silent and rewrites nothing — not even the
                // error banner on the new thread.
                guard let claim = self.pendingEdits[messageID], claim.token == token,
                      claim.generation == self.openGeneration,
                      self.chatID == claim.chatID, self.accountID == claim.accountID
                else { return }
                self.pendingEdits.removeValue(forKey: messageID)
                self.pendingEditBodies.removeValue(forKey: messageID)
                self.error = "edit failed: \(error)"
                // Roll back only when the row still carries the body this
                // attempt applied — a realtime change that landed
                // mid-flight wins over the stale snapshot.
                if let j = self.messages.firstIndex(where: { $0.id == messageID }),
                   self.messages[j].content == body {
                    self.messages[j].content = old
                    self.messages[j].edited = wasEdited
                }
            }
        }
    }

    /// Remove one emoji reaction (optimistic). Unknown ids and
    /// emoji with no local bucket are a no-op (nothing held, nothing
    /// to remove — and no doomed core call whose failure-revert would
    /// conjure a phantom bucket). Present buckets of ANY emoji attempt
    /// the live remove (fid-lists D20: the server may hold extended
    /// reactions now); failures revert + surface verbatim.
    public func removeReaction(messageID: String, emoji: String) {
        guard let i = messages.firstIndex(where: { $0.id == messageID }) else { return }
        guard messages[i].reactions.contains(where: { $0.emoji == emoji }) else { return }
        let before = messages[i].reactions
        messages[i].reactions = Self.withReactionRemoved(before, emoji: emoji, ownID: ownUserID)
        let heldBefore = ownReacted[messageID]
        if var held = ownReacted[messageID] {
            held.remove(emoji)
            ownReacted[messageID] = held
        }
        if isDemo { return }
        guard let id = chatID else { return }
        let token = UUID()
        pendingReactions[messageID, default: [:]][emoji] = PendingReaction(
            token: token, added: false, chatID: id, accountID: accountID,
            generation: openGeneration, heldBefore: heldBefore)
        let hop = coreHop
        Task {
            do {
                _ = try await Task.blocking {
                    try hop.run { try RustCore.removeReaction(chatID: id, messageID: messageID, emoji: emoji) }
                }.value
                if self.pendingReactions[messageID]?[emoji]?.token == token,
                   var ops = self.pendingReactions[messageID] {
                    ops.removeValue(forKey: emoji)
                    self.pendingReactions[messageID] = ops
                }
            } catch {
                // Same currency as the add path: only the current attempt
                // on the current thread reverts and reports.
                guard let op = self.pendingReactions[messageID]?[emoji], op.token == token,
                      op.generation == self.openGeneration,
                      self.chatID == op.chatID, self.accountID == op.accountID
                else { return }
                if var ops = self.pendingReactions[messageID] {
                    ops.removeValue(forKey: emoji)
                    self.pendingReactions[messageID] = ops
                }
                self.revertReaction(
                    messageID: messageID, emoji: emoji, added: false, before: before,
                    heldBefore: op.heldBefore)
                self.error = "react failed: \(error)"
            }
        }
    }

    /// Undo one optimistic reaction change after a core failure (D8):
    /// restore the captured pre-mutation list, but only when the row
    /// still carries our optimistic result — a newer server counts patch
    /// that landed in between wins, and is never blindly reversed.
    /// Own-held state follows the restored row (or re-derives from the
    /// newer server list when one superseded us).
    func revertReaction(
        messageID: String, emoji: String, added: Bool, before: [ReactionCount],
        heldBefore: Set<String>? = nil
    ) {
        guard let i = messages.firstIndex(where: { $0.id == messageID }) else { return }
        let optimistic = added
            ? Self.withReactionAdded(before, emoji: emoji)
            : Self.withReactionRemoved(before, emoji: emoji, ownID: ownUserID)
        guard messages[i].reactions == optimistic else {
            // A newer server patch superseded the optimistic row (its own
            // applyReactions already reconciled holds). Re-derive only
            // when no sibling op is still in flight — never strand one.
            if ownUserID != nil, pendingReactions[messageID]?.isEmpty ?? true {
                ownReacted[messageID] = Self.ownerEmojis(in: messages[i].reactions, ownID: ownUserID)
            }
            return
        }
        messages[i].reactions = before
        // Captured-ownership restore: the failure hands back the hold
        // this attempt took over, plus whatever the restored server list
        // still names — never a bare re-derivation from `before`, which
        // may be partial (an unnamed or absent bucket is not proof we
        // hold nothing). An empty restore removes the key so later reads
        // fall back to the server list.
        let restored = (heldBefore ?? []).union(Self.ownerEmojis(in: before, ownID: ownUserID))
        if restored.isEmpty {
            ownReacted.removeValue(forKey: messageID)
        } else {
            ownReacted[messageID] = restored
        }
    }

    /// Replace one bubble's counts (realtime patch, server truth).
    /// Unknown ids are a no-op — counts never conjure a bubble. When the
    /// owner is known, the session's own-held state reconciles against
    /// the new server list (our optimistic add drops out once the server
    /// list supersedes it).
    public func applyReactions(id: String, reactions: [ReactionCount]) {
        // Journaled even when the row is not on screen: the fresh page
        // may still carry it. Explicit empty lists are real updates.
        journalReactions(id: id, reactions: reactions)
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[i].reactions = reactions
        // Unknown owner: no identity to reconcile against (fail closed,
        // as before — the key is left exactly as it was).
        guard ownUserID != nil else { return }
        // Unknown-vs-absent split: a bucket the wire names us in is a
        // confirmed hold; a bucket that counts reactions WITHOUT naming
        // us is partial (the wire omits unnamed reactors) — our hold and
        // any in-flight op on that emoji survive. Only an absent bucket,
        // or a complete reactor list (names >= count) without us, refutes
        // the hold.
        let pending = pendingReactions[id] ?? [:]
        var next = Self.ownerEmojis(in: reactions, ownID: ownUserID)
        for held in ownReacted[id] ?? [] {
            if next.contains(held) { continue }
            guard let bucket = reactions.first(where: { $0.emoji == held }) else { continue }
            if bucket.reactors.count < bucket.count || pending[held] != nil {
                next.insert(held)
            }
        }
        if next.isEmpty {
            ownReacted.removeValue(forKey: id)
        } else {
            ownReacted[id] = next
        }
    }

    /// Pure add: bump the emoji bucket, or append it (picker order kept).
    public static func withReactionAdded(_ list: [ReactionCount], emoji: String) -> [ReactionCount] {
        var out = list
        if let i = out.firstIndex(where: { $0.emoji == emoji }) {
            out[i] = ReactionCount(emoji: emoji, count: out[i].count + 1, reactors: out[i].reactors)
        } else {
            out.append(ReactionCount(emoji: emoji, count: 1))
            let order = reactionEmojis
            out.sort { (order.firstIndex(of: $0.emoji) ?? Int.max) < (order.firstIndex(of: $1.emoji) ?? Int.max) }
        }
        return out
    }

    /// Pure remove: decrement the emoji bucket; drop it at zero.
    /// Missing emoji leaves the list untouched. With a known owner, our
    /// own reactor entry leaves with the optimistic remove, so the
    /// tooltip never names us after we let go (the wire confirms or the
    /// failure path restores the snapshot).
    public static func withReactionRemoved(
        _ list: [ReactionCount], emoji: String, ownID: String? = nil
    ) -> [ReactionCount] {
        var out = list
        guard let i = out.firstIndex(where: { $0.emoji == emoji }) else { return out }
        if out[i].count > 1 {
            var reactors = out[i].reactors
            if let own = RosterOwnership.normalized(ownID) {
                reactors = reactors.filter { RosterOwnership.normalized($0.id) != own }
            }
            out[i] = ReactionCount(emoji: emoji, count: out[i].count - 1, reactors: reactors)
        } else {
            out.remove(at: i)
        }
        return out
    }

    /// Seconds an own 1:1 tombstone lingers before fading (fid-msgs
    /// D12): real Teams shows the deleter-only tombstone for a few
    /// minutes, then drops the row. Group/channel tombstones persist.
    public static let tombstoneFadeSeconds: UInt64 = 5 * 60
    /// Fade delay in nanoseconds (tests shorten it; production = the above).
    var tombstoneFadeNanos: UInt64 = ConversationStore.tombstoneFadeSeconds * 1_000_000_000
    /// Pending fade timers by message id: a rollback or a retry cancels the
    /// earlier attempt's timer, so a retried delete fades a full interval
    /// after ITS tombstone, never early off the first attempt's clock.
    private var fadeTasks: [String: Task<Void, Never>] = [:]

    /// Record a peer delete (fid-msgs D12): group/channel chats keep a
    /// tombstone bubble; 1:1 drops the row (real Teams shows the
    /// tombstone to the deleter only, so a peer delete is invisible to
    /// us). Unknown id is a no-op. Callers pass the open chat's shape;
    /// core surfaces no wire delete event yet, so sync call sites feed
    /// this when a delete is observed out-of-band.
    public func ingestDeleted(id: String, isOneToOne: Bool = false) {
        // Journaled even when the row is not on screen: the fresh page
        // may still carry it (replay drops it there too).
        journalDelete(id: id)
        guard messages.contains(where: { $0.id == id }) else { return }
        deleteFailedIDs.remove(id)
        if isOneToOne {
            messages = Self.removing(id: id, from: messages)
        } else {
            messages = Self.applyingDelete(id: id, to: messages)
        }
        // The row is gone either way: drop its search index doc like a
        // confirmed own delete does (gap-g6g7), and persist the
        // effective list so the tombstone/removal survives relaunch.
        if let chat = chatID { onDelete?(chat, id) }
        persistHistory()
    }

    /// The last deleted own message (C8d Undo Delete): its chat and text,
    /// so Edit ▸ Undo Delete restores the text as a draft. The server
    /// delete stands — this recovers the words, not the bubble.
    public private(set) var deletedDraft: (chatID: String, text: String)?

    /// Takes the undo-delete draft (consumed: one undo per delete).
    public func takeUndoDelete() -> (chatID: String, text: String)? {
        let d = deletedDraft
        deletedDraft = nil
        return d
    }

    /// Demo-only failure injection (evidence `seed=deletefail`): ids in
    /// this set fail their demo delete deterministically — the bubble
    /// stays with its text and offers Retry, exactly like a refused
    /// live delete, but no wire is ever touched.
    public var demoFailDeleteIDs: Set<String> = []

    /// Delete an own bubble via core; optimistic tombstone, unmarked on
    /// failure. Demo mode tombstones locally. Unknown id is a no-op.
    /// Live mode deletes only own, editable server rows (a failed delete
    /// being retried re-enters through `retryDelete`, which is why a
    /// tombstoned row with a failure flag is still accepted). The 1:1
    /// fade starts only after the server confirms — a late failure can
    /// never find its row already faded away.
    public func deleteMessage(id: String, isOneToOne: Bool = false) {
        guard messages.contains(where: { $0.id == id }) else { return }
        if isDemo {
            if demoFailDeleteIDs.contains(id) {
                // Deterministic demo refusal (no wire): the row takes the
                // failed-delete form with Retry, via the same flags the
                // live failure path sets.
                deleteFailedIDs.insert(id)
                error = "delete failed: demo refusal"
                return
            }
            if let chat = chatID, let before = messages.first(where: { $0.id == id }) {
                deletedDraft = (chat, before.content)
            }
            messages = Self.applyingDelete(id: id, to: messages)
            if let chat = chatID { onDelete?(chat, id) }
            if isOneToOne { scheduleTombstoneFade(id: id) }
            return
        }
        guard let chat = chatID,
              let before = messages.first(where: { $0.id == id })
        else { return }
        let isRetry = deleteFailedIDs.contains(id)
        guard Self.isVerifiedOwner(before, ownName: ownDisplayName, ownID: ownUserID),
              !SendReconcile.isLocalRow(before),
              (!before.deleted || isRetry)
        else { return }
        if !before.content.isEmpty { deletedDraft = (chat, before.content) }
        messages = Self.applyingDelete(id: id, to: messages)
        failedIDs.remove(id)
        deleteFailedIDs.remove(id)
        let token = UUID()
        pendingDeletes[id] = PendingMutation(
            token: token, chatID: chat, accountID: accountID, generation: openGeneration)
        let hop = coreHop
        let wire = deleteTransport
        Task {
            do {
                try await Task.blocking {
                    try hop.run { try wire(chat, id) }
                }.value
                // Only the current attempt on the current thread confirms:
                // a newer retry owns the row, and a chat/account switch
                // (or reopened list) owns nothing — no index drop, no fade
                // into another thread.
                guard let claim = self.pendingDeletes[id], claim.token == token,
                      claim.generation == self.openGeneration,
                      self.chatID == claim.chatID, self.accountID == claim.accountID
                else { return }
                self.pendingDeletes.removeValue(forKey: id)
                self.fadeTasks.removeValue(forKey: id)?.cancel()
                self.onDelete?(chat, id)
                if isOneToOne { self.scheduleTombstoneFade(id: id) }
            } catch {
                // Currency first: a superseded attempt (newer retry, a
                // chat/account switch, a reopened list) stays silent — it
                // must not clear the new thread's undo draft or flag the
                // id failed there.
                guard let claim = self.pendingDeletes[id], claim.token == token,
                      claim.generation == self.openGeneration,
                      self.chatID == claim.chatID, self.accountID == claim.accountID
                else { return }
                self.pendingDeletes.removeValue(forKey: id)
                self.fadeTasks.removeValue(forKey: id)?.cancel()
                // Not confirmed: the original bubble comes back (same
                // row, fields intact) and the row offers Retry. Nothing
                // was deleted, so there is nothing to undo — but only
                // withdraw the draft this attempt armed (a newer delete's
                // draft wins).
                if !before.content.isEmpty,
                   self.deletedDraft?.chatID == chat, self.deletedDraft?.text == before.content {
                    self.deletedDraft = nil
                }
                self.error = "delete failed: \(error)"
                if let j = self.messages.firstIndex(where: { $0.id == id }) {
                    self.messages[j] = Self.restoringAfterFailedDelete(before: before, current: self.messages[j])
                }
                self.deleteFailedIDs.insert(id)
            }
        }
    }

    /// Retry a delete the server did not confirm (same bubble, no dupe).
    public func retryDelete(id: String, isOneToOne: Bool = false) {
        guard deleteFailedIDs.contains(id) else { return }
        deleteMessage(id: id, isOneToOne: isOneToOne)
    }

    /// Drop a 1:1 tombstone after the fade interval. No-op when the row
    /// is gone or was unmarked (delete failure rolled back).
    private func scheduleTombstoneFade(id: String) {
        fadeTasks.removeValue(forKey: id)?.cancel()
        let nanos = tombstoneFadeNanos
        let gen = openGeneration
        let chat = chatID
        let acct = accountID
        fadeTasks[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            self.fadeTasks[id] = nil
            // A fade belongs to the thread that armed it: a chat/account
            // switch (or reopened list) since disowns the timer.
            guard gen == self.openGeneration,
                  self.chatID == chat, self.accountID == acct,
                  self.messages.contains(where: { $0.id == id && $0.deleted })
            else { return }
            self.messages = Self.removing(id: id, from: self.messages)
        }
    }

    /// Rollback of an unconfirmed delete: the pre-delete bubble, except that
    /// anything that landed on the tombstone while the request was in flight
    /// (an edit, a reaction) is kept rather than overwritten by the snapshot.
    /// Parsed payload fields always come from the snapshot: the tombstone
    /// clears them, so the in-flight row never carries newer ones.
    static func restoringAfterFailedDelete(before: ChatMessage, current: ChatMessage) -> ChatMessage {
        var out = before
        if !current.content.isEmpty {
            out.content = current.content
            out.edited = current.edited
        }
        if !current.reactions.isEmpty { out.reactions = current.reactions }
        return out
    }

    /// Re-apply still-claimed optimistic mutations over a freshly merged
    /// page (open + refresh): a pending edit body or tombstone is newer
    /// than the page's copy (the server hasn't confirmed it yet), so the
    /// merge must not silently revert it. Claims are scoped to this
    /// chat/account/generation — a superseding retry, a newer edit, or a
    /// switch owns the row now. Failure paths still roll back against
    /// these same claims.
    private func reapplyPendingMutations(to list: [ChatMessage], chatID: String) -> [ChatMessage] {
        guard !pendingEdits.isEmpty || !pendingDeletes.isEmpty,
              self.chatID == chatID
        else { return list }
        var out = list
        for (id, body) in pendingEditBodies {
            guard let claim = pendingEdits[id],
                  claim.chatID == chatID, claim.accountID == accountID,
                  claim.generation == openGeneration,
                  let i = out.firstIndex(where: { $0.id == id }),
                  !out[i].deleted, out[i].content != body
            else { continue }
            out[i].content = body
            out[i].edited = true
        }
        for (id, claim) in pendingDeletes {
            guard claim.chatID == chatID, claim.accountID == accountID,
                  claim.generation == openGeneration,
                  out.contains(where: { $0.id == id && !$0.deleted })
            else { continue }
            out = Self.applyingDelete(id: id, to: out)
        }
        return out
    }

    /// Pure edit: rewrite content in place + mark edited; unknown id unchanged.
    public static func applyingEdit(id: String, content: String, to list: [ChatMessage]) -> [ChatMessage] {
        var out = list
        guard let i = out.firstIndex(where: { $0.id == id }) else { return out }
        out[i].content = content
        out[i].edited = true
        return out
    }

    /// Pure delete: drop the bubble; unknown id unchanged. Kept for
    /// 1:1 peer deletes (deleter-only tombstones) + tombstone fades.
    public static func removing(id: String, from list: [ChatMessage]) -> [ChatMessage] {
        list.filter { $0.id != id }
    }

    /// Pure tombstone (fid-msgs D12): mark deleted in place (row stays);
    /// content/raw/reactions/cards/mentions/subject clear so the tombstone
    /// leaks no old text to Copy, previews, or search. Unknown id unchanged.
    public static func applyingDelete(id: String, to list: [ChatMessage]) -> [ChatMessage] {
        var out = list
        guard let i = out.firstIndex(where: { $0.id == id }) else { return out }
        out[i].content = ""
        out[i].raw = nil
        out[i].reactions = []
        out[i].edited = false
        out[i].loopCards = nil
        out[i].subject = nil
        out[i].mentionEntities = nil
        out[i].deleted = true
        return out
    }

    /// Pure upsert: new id appends; known id rewrites content in place and
    /// marks the bubble edited.
    public static func upsert(_ message: ChatMessage, into list: [ChatMessage]) -> [ChatMessage] {
        var out = list
        if let i = out.firstIndex(where: { $0.id == message.id }) {
            // Same-content redelivery is not an edit: no marker.
            if out[i].content != message.content {
                out[i].content = message.content
                out[i].edited = true
            }
        } else {
            out.append(message)
        }
        return out
    }

    static func nowISO() -> String {
        isoPlain.string(from: Date())
    }

    // MARK: - Demo mode (canned messages for offline shots)

    /// Canned owner MRI behind the demo thread's "Me" reactor entries
    /// (DemoData.reactionsMessages). Lets toggle resolve "mine" offline
    /// the same stable-id way live does — including the peer-only-heart
    /// case, where the first click must add, not remove.
    public static let demoOwnerID = "8:orgid:demo-u-me"

    public static func demo() -> ConversationStore {
        let s = ConversationStore()
        s.isDemo = true
        s.chatID = "demo"
        s.chatName = "Design Sync"
        s.messages = demoMessages
        s.didLoad = true
        s.ownUserID = demoOwnerID
        return s
    }

    public nonisolated static let demoMessages: [ChatMessage] = [
        ChatMessage(
            id: "demo-1", sender: "Megan Harper",
            timestamp: "2026-09-22T09:02:11Z",
            content: "Morning! Design sync in 10. Today: onboarding flow + empty states."),
        ChatMessage(
            id: "demo-2", sender: "Tom Becker",
            timestamp: "2026-09-22T09:04:47Z",
            content: "Pushed new mocks for the chat window last night — bubbles, timestamps, the works."),
        ChatMessage(
            id: "demo-3", sender: "Megan Harper",
            timestamp: "2026-09-22T09:06:02Z",
            content: "Love the bubble alignment. Can we keep edited messages in place instead of re-sorting?"),
        ChatMessage(
            id: "demo-4", sender: "Me",
            timestamp: "2026-09-22T09:07:30Z",
            content: "Yes — an edited message stays right where it was.", isOwn: true),
        ChatMessage(
            id: "demo-5", sender: "Tom Becker",
            timestamp: "2026-09-22T09:09:15Z",
            content: "And sending holds up on a flaky connection? No lost drafts?"),
        ChatMessage(
            id: "demo-6", sender: "Me",
            timestamp: "2026-09-22T09:10:41Z",
            content: "It shows up right away and confirms once it's delivered. If it fails, you can retry.", isOwn: true),
        ChatMessage(
            id: "demo-7", sender: "Megan Harper",
            timestamp: "2026-09-22T09:12:05Z",
            content: "Ship it. I'll take screenshots for the review deck."),
    ]

    // MARK: - Rich demo (om-convrich: mentions, code, edits, failure, 2 days)

    /// Canned store exercising every rich state: day separators (yesterday +
    /// today), @mentions, code blocks, backticks, a link, an edited bubble,
    /// and one failed own send with retry. Timestamps float off now so the
    /// separators always read Yesterday/Today. Offline, no sign-in.
    public static func demoRich() -> ConversationStore {
        let s = ConversationStore()
        s.isDemo = true
        s.chatID = "demo-rich"
        s.chatName = "Q3 Review Deck"
        s.messages = richDemoMessages()
        s.didLoad = true
        s.failedIDs = ["rich-fail"]
        return s
    }

    public nonisolated static func richDemoMessages(now: Date = DemoClock.now) -> [ChatMessage] {
        func iso(_ d: Date) -> String {
            d.ISO8601Format() // == isoPlain output; nonisolated-safe
        }
        func at(dayOffset: Int, h: Int, m: Int) -> Date {
            var cal = Calendar.current
            cal.timeZone = TimeZone.current
            let base = cal.date(byAdding: .day, value: dayOffset, to: now) ?? now
            return cal.date(bySettingHour: h, minute: m, second: 0, of: base) ?? base
        }
        return [
            ChatMessage(
                id: "rich-1", sender: "Megan Harper",
                timestamp: iso(at(dayOffset: -1, h: 16, m: 2)),
                content: "Kicking off the review deck. @Tom Becker can you take the code samples?",
                raw: "<p>Kicking off the review deck. <at id=\"8:t\">@Tom Becker</at> can you take the code samples?</p>"),
            ChatMessage(
                id: "rich-2", sender: "Tom Becker",
                timestamp: iso(at(dayOffset: -1, h: 16, m: 5)),
                content: "On it. Last night's release notes are here: https://example.com/deploys/42",
                raw: "<p>On it. Last night's release notes are here: <a href=\"https://example.com/deploys/42\">https://example.com/deploys/42</a></p>"),
            ChatMessage(
                id: "rich-3", sender: "Tom Becker",
                timestamp: iso(at(dayOffset: -1, h: 16, m: 7)),
                content: "Here's the header fix — run `git pull` first, then:\nlet height = row.measure(width) // once per width",
                raw: "<p>Here's the header fix — run `git pull` first, then:</p><pre>let height = row.measure(width) // once per width</pre>"),
            ChatMessage(
                id: "rich-4", sender: "Me",
                timestamp: iso(at(dayOffset: 0, h: 9, m: 1)),
                content: "Morning — the Q3 numbers are in the shared folder.",
                isOwn: true),
            ChatMessage(
                id: "rich-5", sender: "Megan Harper",
                timestamp: iso(at(dayOffset: 0, h: 9, m: 4)),
                content: "Thanks. @Jordan Fox can you check the timeline slide before 10?",
                raw: "<p>Thanks. <at id=\"8:me\">@Jordan Fox</at> can you check the timeline slide before 10?</p>",
                edited: true),
            ChatMessage(
                id: "rich-6", sender: "Me",
                timestamp: iso(at(dayOffset: 0, h: 9, m: 6)),
                content: "Checked — it reads well. I tightened the `Q3 targets` table.",
                isOwn: true),
            ChatMessage(
                id: "rich-fail", sender: "Me",
                timestamp: iso(at(dayOffset: 0, h: 9, m: 8)),
                content: "Sending the final deck to the client now.",
                isOwn: true),
        ]
    }

    // MARK: - Pure conversation helpers (moved verbatim from
    // ConversationView.swift in the scratch-ui rebuild; the view was
    // deleted, the helpers stay on the store).

    /// Prefetch gate (om-fix-tabs): Shared loads on every chat change,
    /// whatever tab is showing — by the time the user taps Shared the
    /// rows are cached and the switch is instant (native, no wait, no
    /// custom transition). Pure, testable.
    public nonisolated static func shouldPrefetchShared(sharedChatID: String?, chatID: String?) -> Bool {
        guard let chatID else { return false }
        return sharedChatID != chatID
    }

    nonisolated static func appendGIF(_ url: String, to draft: String) -> String {
        draft.isEmpty ? url : "\(draft) \(url)"
    }

    /// Shot-hook parse (om-history): `--scroll-to <message-id>` lands the
    /// initial scroll on that bubble. Pure, testable.
    nonisolated static func scrollTarget(args: [String]) -> String? {
        guard let i = args.firstIndex(of: "--scroll-to"), i + 1 < args.count else { return nil }
        let id = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    /// How a reply is posted (core-a). Channels: into the thread chain
    /// under the root post (`<channel>;messageid=<root>`), never a new
    /// top-level quoted post. Chats: a quote reply to the bubble.
    public enum ReplyRoute: Equatable, Sendable {
        case thread(rootID: String)
        case quote(parentID: String)

        /// Id the optimistic bubble links to (`reply_to`).
        public var linkID: String {
            switch self {
            case .thread(let root): root
            case .quote(let parent): parent
            }
        }
    }

    /// True for channel conversations: live `19:…@thread.tacv2` /
    /// legacy `@thread.skype` (ost `is_channel_conversation_id`), plus
    /// demo channel ids (`demo-chan-…`).
    nonisolated public static func isChannelConversation(_ chatID: String?) -> Bool {
        let t = (chatID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("demo-chan-") { return true }
        return t.hasPrefix("19:") && (t.hasSuffix("@thread.tacv2") || t.hasSuffix("@thread.skype"))
    }

    /// Pure reply routing. A channel reply's root is the parent's own
    /// root (`reply_to`, i.e. replying to a reply stays in its chain),
    /// else the parent itself (it is a root post).
    nonisolated public static func replyRoute(chatID: String?, parent: ChatMessage) -> ReplyRoute {
        guard isChannelConversation(chatID) else { return .quote(parentID: parent.id) }
        let root = parent.reply_to?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .thread(rootID: root.isEmpty ? parent.id : root)
    }

    /// Composer placeholder per surface (fid-msgs D14): channel
    /// threads say "Reply", plain chats say "Type a message...".
    nonisolated static func composerPlaceholder(chatID: String?) -> String {
        ChannelTabsStore.isChannelID(chatID ?? "") ? "Reply" : "Type a message..."
    }

    /// Shot-hook arming gate (F5): the catch-up popover auto-opens
    /// only with explicit intent, unarmed, and a non-empty thread.
    public nonisolated static func shouldArmCatchUpShot(
        autoOpen: Bool, armed: Bool, messageCount: Int
    ) -> Bool {
        autoOpen && !armed && messageCount > 0
    }
}
