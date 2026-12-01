// CatchUpDigest.swift — AICATCH lane: the cross-conversation catch-up
// behind the Catch Up window.
//
// Fed by message arrivals (realtime feed, fetched history, demo seed).
// Mentions of the user / @everyone are flagged the moment a message
// lands (deterministic, from mention entities — never the model) in
// every mode but Off. Summaries:
//   - Off: nothing is kept and nothing runs.
//   - When I click: summaries run only on "Update Now".
//   - Always up to date: a debounced background cycle re-summarizes
//     ONLY conversations whose messages changed since their last
//     summary, newest activity first, at most `maxChatsPerCycle` per
//     cycle, at utility priority; a conversation with a previous
//     summary folds in just its new messages (one small call). Idle =
//     no timer at all. Low Power Mode or thermal state ≥ .serious
//     pause the cycle; it resumes when conditions clear.
// UI stability: entries update in place (same id), the old summary
// stays until its replacement lands, and nothing clears on refresh.
//
// CATCHTABS: period tabs (24 hours / 3 days / 5 days / 2 weeks). Every
// summary and mention is HARD-bounded by message age for its period;
// each period keeps its own summaries, so switching tabs paints from
// cache at once and only the selected period is kept current. Model
// input passes the deterministic noise filter + salience ranking and
// every summary gets the deterministic bullet pass (CatchUpFilter.swift).
// Nothing older than the longest period is held. Older history for the
// longer periods comes from a bounded, utility-priority backfill.
//
// The leak that put a last-week lunch order into a "current" summary:
// nothing bounded message age. Seeds took each unread chat's newest 60
// messages whatever their age, every fetched history page (including
// scrolling back a week) was ingested and re-summarized, and the
// incremental path folded new messages into the previous summary, so
// content never aged out of it. Now: ingest drops anything older than
// two weeks, input is period-bounded, and the incremental path runs only
// while the oldest message behind the previous summary is still inside
// the period.
import Combine
import Foundation

/// One older-history page read for a longer period: the messages plus
/// whether history is now known complete back to `since`. The digest
/// only advances `coveredSince` on `complete`; a truncated or failed
/// read retries on the next cycle instead of asserting completeness.
public struct CatchUpBackfillResult: Sendable {
    public var messages: [ChatMessage]
    public var complete: Bool

    public init(messages: [ChatMessage], complete: Bool) {
        self.messages = messages
        self.complete = complete
    }
}

@MainActor
public final class CatchUpDigestStore: ObservableObject {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let chatID: String
        public var chatName: String
        public var text: String
        public var updatedAt: Date
        /// Newest message timestamp at summary time (sort key).
        public var lastActivity: String
        public var id: String { chatID }
    }

    public enum Pause: Equatable, Sendable {
        case lowPower, thermal
    }

    /// Selected period tab (persisted).
    @Published public private(set) var period: CatchUpPeriod
    /// Mentions section collapsed (persisted).
    @Published public var mentionsCollapsed: Bool {
        didSet { defaults.set(mentionsCollapsed, forKey: Self.collapsedKey) }
    }
    /// Summaries for the selected period, newest activity first.
    @Published public private(set) var entries: [Entry] = []
    /// Flagged mentions inside the selected period, newest first.
    @Published public private(set) var mentions: [CatchUpMention] = []
    /// Conversation being summarized now (nil when idle).
    @Published public private(set) var working: String?
    /// Name of `working` (a first summary streams in before its entry).
    @Published public private(set) var workingName: String?
    /// Streaming text for `working` (cumulative), nil when none.
    @Published public private(set) var streamingText: String?
    /// Conversations with messages newer than their summary (selected period).
    @Published public private(set) var pending = 0
    @Published public private(set) var paused: Pause?
    @Published public private(set) var lastError: String?
    /// Why tag mentions (@tag) can't be sorted right now (the tag read
    /// failed); nil when tags loaded or aren't needed. Shown in the
    /// Catch Up status bar with a Retry (`retryTags`).
    @Published public private(set) var tagsError: String?
    /// Re-run the tag read (set by the app; nil in demo).
    public var retryTags: (() -> Void)?
    /// True once any cycle finished (first-ever load vs refresh).
    @Published public private(set) var hasRunOnce = false
    /// Periods whose summaries have been filled at least once.
    @Published public private(set) var filledPeriods: Set<CatchUpPeriod> = []

    /// The selected period has no summaries yet and is being filled.
    public var isFilling: Bool { working != nil && !filledPeriods.contains(period) }

    /// Coalescing window between an arrival and the cycle it triggers.
    public var debounce: Duration = .seconds(30)
    /// Delay before filling a newly selected tab (Always up to date).
    public var fillDelay: Duration = .seconds(1)
    /// Cap on conversations summarized per background cycle.
    public var maxChatsPerCycle = 3
    /// Cap per user-initiated cycle (Update Now, a tab switch).
    public var maxChatsPerUserCycle = 10
    /// Older-history backfills per cycle (each is ≤ a few pages).
    public var maxBackfillsPerCycle = 3
    public static let maxMessagesPerChat = 400
    public static let maxMentions = 50
    /// Cap on held conversations (oldest activity evicted first).
    public static let maxThreads = 100
    static let collapsedKey = "catchup.mentionsCollapsed"

    /// Completed summaries (measurement + tests).
    public private(set) var summariesRun = 0

    /// Signed-in identity for mention flagging (set by the app).
    public var ownerMRI: () -> String? = { nil }
    public var ownerDisplayName: () -> String = { "" }
    /// Lowercased names of Teams tags that include the user.
    public var ownerTags: () -> Set<String> = { [] }
    /// Clock (demo pins it; tests fix it).
    public var now: () -> Date = { Date() }
    /// Conversations to read when the digest starts empty (the app
    /// supplies unread/recent threads; demo supplies demo threads).
    public var seed: () -> [(chatID: String, chatName: String, messages: [ChatMessage])] = { [] }
    /// Older history for one conversation back to a date (read-only
    /// page fetches, bounded by the app). Nil = no backfill (demo).
    public var backfill: ((_ chatID: String, _ since: Date) async -> CatchUpBackfillResult)?
    public let feedback: CatchUpFeedbackStore

    private struct Summarized {
        var key: ThreadSummaryCache.Key
        var firstID: String?
        var lastID: String?
        /// Fingerprint of the exact input prefix previously summarized
        /// (ids + contents through `lastID`): the incremental fold
        /// reuses the old text only while this prefix is identical.
        /// Nil = never fold (noise-only or legacy record).
        var prefixFingerprint: Int?
    }

    private struct Thread {
        var name: String
        var messages: [ChatMessage] = []
        var summarized: [CatchUpPeriod: Summarized] = [:]
        /// History is known complete back to this date.
        var coveredSince: Date?
    }

    private var threads: [String: Thread] = [:]
    private var byPeriod: [CatchUpPeriod: [Entry]] = [:]
    private var allMentions: [CatchUpMention] = []
    private var seeded = false
    /// Conversations by latest arrival, newest last.
    private var order: [String] = []
    /// Conversations needing a summary for the selected period.
    private var dirty: Set<String> = []
    /// Pending debounce sleep (cancelled on manual refresh, tab switch,
    /// mode change, pause). Separate from the active cycle below so a
    /// mode change can actually stop in-flight work.
    private var debounceTask: Task<Void, Never>?
    /// The active cycle, if any (cancelled on manual refresh, mode change).
    private var cycleTask: Task<Void, Never>?
    /// Whether the active cycle was user-initiated: thermal/low-power
    /// pauses stop automatic work already underway, never a cycle the
    /// user explicitly asked for. Set in `launch`, read only while
    /// `cycleTask != nil`.
    private var cycleUserInitiated = false
    /// Retires in-flight mutations: bumped on every mode change and
    /// manual refresh. Post-suspension work applies only to its owner.
    private var runGen = 0
    private var running = false
    private var observers: [NSObjectProtocol] = []

    /// d1-accounts (A4): stop the fill cycle and drop every thread,
    /// entry, mention and summary marker. Threads are keyed by chat ID
    /// alone, so without this the new account's digest keeps the old
    /// account's conversations until the next cycle overwrites them.
    /// Retires in-flight cycles too (generation bump): a pre-switch
    /// cycle must not publish into the new account.
    public func resetForAccount() {
        invalidateForAccountChange()
        tagsError = nil
        summariesRun = 0
    }
    private let transport: any CatchUpTransport
    private let mode: () -> CatchUpMode
    private let conditions: () -> (lowPower: Bool, thermal: ProcessInfo.ThermalState)
    private let defaults: UserDefaults

    public init(
        transport: any CatchUpTransport,
        mode: @escaping () -> CatchUpMode,
        conditions: (() -> (lowPower: Bool, thermal: ProcessInfo.ThermalState))? = nil,
        observeSystem: Bool = true,
        defaults: UserDefaults = .standard,
        feedback: CatchUpFeedbackStore? = nil
    ) {
        self.transport = transport
        self.mode = mode
        self.defaults = defaults
        self.feedback = feedback ?? CatchUpFeedbackStore(defaults: defaults)
        period = defaults.string(forKey: CatchUpPeriod.defaultsKey).flatMap(CatchUpPeriod.init(rawValue:)) ?? .day
        mentionsCollapsed = defaults.bool(forKey: Self.collapsedKey)
        self.conditions = conditions ?? {
            (ProcessInfo.processInfo.isLowPowerModeEnabled, ProcessInfo.processInfo.thermalState)
        }
        if observeSystem {
            let nc = NotificationCenter.default
            for name in [Notification.Name.NSProcessInfoPowerStateDidChange,
                         ProcessInfo.thermalStateDidChangeNotification]
            {
                observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.systemConditionsChanged() }
                })
            }
        }
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        debounceTask?.cancel()
        cycleTask?.cancel()
    }

    /// Filter inputs for one conversation (the inspector uses it too).
    public func filterContext(chatID: String?) -> CatchUpFilterContext {
        CatchUpFilterContext(now: now(), chatID: chatID, ownerMRI: ownerMRI(), ownerDisplayName: ownerDisplayName(),
                             ownerTags: ownerTags(), feedback: feedback.value)
    }

    // MARK: - Input

    /// New or fetched messages for one conversation. No-op when Off.
    /// Messages older than the longest period are never held.
    public func ingest(chatID: String, chatName: String, messages: [ChatMessage]) {
        guard mode() != .off else { return }
        let fresh = CatchUpBound.messages(messages, period: .longest, now: now())
        guard !fresh.isEmpty else { return }
        merge(chatID: chatID, chatName: chatName, messages: fresh)
        // Re-flag the whole held thread (replace semantics below), so an
        // edit or detag that drops a mention clears it instead of leaving
        // the stale flag behind.
        let held = threads[chatID]?.messages ?? fresh
        flagMentions(in: held, chatID: chatID, chatName: threads[chatID]?.name ?? chatName)
        order.removeAll { $0 == chatID }
        order.append(chatID)
        let at = now()
        if isDirty(chatID, period, at) { dirty.insert(chatID) } else { dirty.remove(chatID) }
        if dirty.count != pending { pending = dirty.count }
        if mode() == .alwaysUpToDate { schedule(after: debounce) }
    }

    private func merge(chatID: String, chatName: String, messages: [ChatMessage]) {
        var t = threads[chatID] ?? Thread(name: chatName)
        if !chatName.isEmpty { t.name = chatName }
        var byID: [String: Int] = [:]
        for (i, m) in t.messages.enumerated() { byID[m.id] = i }
        for m in messages {
            if let i = byID[m.id] { t.messages[i] = m } else {
                byID[m.id] = t.messages.count
                t.messages.append(m)
            }
        }
        t.messages.sort { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }
        if t.messages.count > Self.maxMessagesPerChat {
            t.messages.removeFirst(t.messages.count - Self.maxMessagesPerChat)
        }
        threads[chatID] = t
        // Bound the thread count (oldest activity evicted first). The
        // cycle works newest-first, so its head picks are evicted last.
        while threads.count > Self.maxThreads {
            guard let oldest = order.first else { break }
            order.removeFirst()
            threads.removeValue(forKey: oldest)
            dirty.remove(oldest)
        }
    }

    /// Stored message count for one conversation (measurement seam).
    func storedMessageCount(chatID: String) -> Int {
        threads[chatID]?.messages.count ?? 0
    }

    /// Tab switch: paints the period's cached summaries at once, then
    /// fills what changed in the background (Always up to date), or on
    /// this click (When I click, once the user has caught up before).
    public func select(_ p: CatchUpPeriod) {
        guard p != period else { return }
        period = p
        defaults.set(p.rawValue, forKey: CatchUpPeriod.defaultsKey)
        publishSelected()
        guard !running else { return } // the running cycle re-checks at its end
        switch mode() {
        case .off: break
        case .alwaysUpToDate:
            debounceTask?.cancel()
            debounceTask = nil
            schedule(after: fillDelay)
        case .onClick:
            if hasRunOnce, pending > 0 { launch(userInitiated: true) }
        }
    }

    /// Setting change: Off drops everything and stops; on-click stops
    /// the background cycle; always-up-to-date seeds (when empty) and
    /// starts one soon.
    public func modeChanged(_ m: CatchUpMode) {
        switch m {
        case .off:
            invalidateForAccountChange()
        case .onClick:
            // Retire in-flight work: the semantics changed under it.
            runGen += 1
            debounceTask?.cancel()
            debounceTask = nil
            cycleTask?.cancel()
            cycleTask = nil
            cycleUserInitiated = false
            running = false
            seedIfNeeded()
        case .alwaysUpToDate:
            runGen += 1
            debounceTask?.cancel()
            debounceTask = nil
            cycleTask?.cancel()
            cycleTask = nil
            cycleUserInitiated = false
            running = false
            seedIfNeeded()
            schedule(after: .seconds(2))
        }
    }

    /// Account change or Off: drop every held thread, summary, mention
    /// and cursor, stop all work, and retire in-flight mutations via
    /// the generation bump, so the cancelled cycle keeps nothing (no
    /// stale entries, flags or cursors after reset).
    public func invalidateForAccountChange() {
        runGen += 1
        debounceTask?.cancel()
        debounceTask = nil
        cycleTask?.cancel()
        cycleTask = nil
        cycleUserInitiated = false
        // Synchronous release: the retired cycle's defer skips it (its
        // generation is stale), so without this no cycle could launch.
        running = false
        threads = [:]
        byPeriod = [:]
        allMentions = []
        order = []
        dirty = []
        seeded = false
        entries = []
        mentions = []
        filledPeriods = []
        hasRunOnce = false
        working = nil
        workingName = nil
        streamingText = nil
        pending = 0
        paused = nil
        lastError = nil
    }

    func setTagsError(_ message: String?) { tagsError = message }

    /// User-initiated refresh (Catch Up window): runs now, ignoring
    /// the debounce and the power pause (the user asked).
    public func updateNow() {
        guard mode() != .off else { return }
        seedIfNeeded()
        // Cancel the pending/active cycle and retire its mutations:
        // the retry must re-run failed input, not no-op on a recorded
        // cursor or return behind a superseded cycle.
        runGen += 1
        debounceTask?.cancel()
        debounceTask = nil
        cycleTask?.cancel()
        cycleTask = nil
        cycleUserInitiated = false
        running = false
        launch(userInitiated: true)
    }

    // MARK: - Selected-period views

    private func bounded(_ t: Thread, _ p: CatchUpPeriod, _ at: Date) -> [ChatMessage] {
        CatchUpBound.messages(t.messages, period: p, now: at)
    }

    /// Revisioned input fingerprint: message ids + contents AND the
    /// feedback set (a new dismissal refines differently, so it must
    /// mark the conversation dirty). Cutoff crossings change the
    /// bounded set, so they invalidate through the same key.
    private func summaryKey(_ chatID: String, _ p: CatchUpPeriod, _ msgs: [ChatMessage]) -> ThreadSummaryCache.Key {
        let base = ThreadSummaryCache.key(chatID: "\(chatID)|\(p.rawValue)", messages: msgs)
        var hasher = Hasher()
        hasher.combine(base.fingerprint)
        let fb = feedback.value
        hasher.combine(fb.dismissals.count)
        for d in fb.dismissals {
            hasher.combine(d.text)
            hasher.combine(d.chatID)
        }
        return ThreadSummaryCache.Key(accountID: base.accountID, chatID: base.chatID, count: base.count,
                                      newestID: base.newestID, fingerprint: hasher.finalize())
    }

    /// Fingerprint of a whole model input (ids + contents).
    private func inputFingerprint(_ input: [ChatMessage]) -> Int {
        var hasher = Hasher()
        for m in input {
            hasher.combine(m.id)
            hasher.combine(m.content)
        }
        return hasher.finalize()
    }

    /// Fingerprint of `input`'s prefix through `lastID`, nil when
    /// `lastID` is gone (the caller must fully re-read).
    private func prefixFingerprint(_ input: [ChatMessage], through lastID: String) -> Int? {
        guard let end = input.lastIndex(where: { $0.id == lastID }) else { return nil }
        return inputFingerprint(Array(input[...end]))
    }

    private func isDirty(_ chatID: String, _ p: CatchUpPeriod, _ at: Date) -> Bool {
        guard let t = threads[chatID] else { return false }
        let b = bounded(t, p, at)
        guard !b.isEmpty else { return false }
        return summaryKey(chatID, p, b) != t.summarized[p]?.key
    }

    /// Full recount for the selected period (tab switch, cycle end);
    /// an arrival updates only its own conversation.
    private func recountPending() {
        let at = now()
        dirty = Set(order.filter { isDirty($0, period, at) })
        if dirty.count != pending { pending = dirty.count }
    }

    /// Entries + mentions for the selected period; entries whose
    /// conversation has no message left inside the period drop.
    private func publishSelected() {
        let at = now()
        prune(at: at)
        var list = byPeriod[period] ?? []
        list.removeAll { e in threads[e.chatID].map { bounded($0, period, at).isEmpty } ?? true }
        byPeriod[period] = list
        if list != entries { entries = list }
        publishMentions(at)
        recountPending()
    }

    /// Age-out stored input as time advances: messages older than the
    /// longest period leave their threads, and mentions older than it
    /// leave the retained set. Without this, old content occupies the
    /// per-thread cap and re-ages into every later key comparison.
    /// (Display already filters by cutoff; this bounds the storage.)
    private func prune(at: Date) {
        let floor = CatchUpPeriod.longest.cutoff(now: at)
        for (id, var t) in threads {
            // Two-ended: drop aged-out history AND future-dated rows (clock
            // skew), so neither occupies the per-thread cap nor re-ages
            // into a later comparison.
            let kept = t.messages.filter {
                let d = CatchUpBound.date($0) ?? .distantPast
                return d >= floor && d <= at
            }
            if kept.count != t.messages.count {
                t.messages = kept
                threads[id] = t
            }
        }
        allMentions.removeAll {
            (TeamsTime.parseISO($0.timestamp.trimmingCharacters(in: .whitespaces)) ?? .distantPast) < floor
        }
    }

    private func publishMentions(_ at: Date) {
        let cutoff = period.cutoff(now: at)
        let m = Array(allMentions.filter {
            let ts = TeamsTime.parseISO($0.timestamp.trimmingCharacters(in: .whitespaces)) ?? .distantPast
            return ts >= cutoff && ts <= at
        }.prefix(Self.maxMentions))
        if m != mentions { mentions = m }
    }

    // MARK: - Cycle

    /// Seeds once per on-period. Not "when empty": a conversation opened
    /// before the mode switch (its history is ingested) must not stop the
    /// unread conversations from being seeded. Re-ingesting a thread that
    /// is already held only merges by message id.
    private func seedIfNeeded() {
        guard !seeded else { return }
        let picks = seed()
        guard !picks.isEmpty else { return }
        seeded = true
        for s in picks { ingest(chatID: s.chatID, chatName: s.chatName, messages: s.messages) }
    }

    /// Starts the active cycle unless one is already running.
    private func launch(userInitiated: Bool) {
        guard cycleTask == nil, !running else { return }
        cycleUserInitiated = userInitiated
        cycleTask = Task { [weak self] in
            await self?.runCycle(userInitiated: userInitiated)
        }
    }

    private func schedule(after delay: Duration) {
        guard debounceTask == nil, cycleTask == nil, !running, pending > 0, mode() == .alwaysUpToDate else { return }
        if let p = currentPause() {
            paused = p
            return
        }
        debounceTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.launch(userInitiated: false)
        }
    }

    private func currentPause() -> Pause? {
        let c = conditions()
        if c.lowPower { return .lowPower }
        if c.thermal == .serious || c.thermal == .critical { return .thermal }
        return nil
    }

    private func systemConditionsChanged() {
        let p = currentPause()
        guard p != paused else { return }
        paused = p
        if p != nil {
            debounceTask?.cancel()
            debounceTask = nil
            // A power/thermal pause stops automatic work already underway
            // (a user-initiated cycle keeps running: the user asked). The
            // generation bump retires the cycle's post-suspension writes;
            // the cancellation reaches its worker via the handler below.
            if cycleTask != nil, !cycleUserInitiated {
                runGen += 1
                cycleTask?.cancel()
                cycleTask = nil
                cycleUserInitiated = false
                running = false
            }
        } else {
            schedule(after: .seconds(5))
        }
    }

    /// One cycle over the SELECTED period only: up to the cap of changed
    /// conversations, newest activity first. Test seam (internal).
    func runCycle(userInitiated: Bool) async {
        let gen = runGen
        guard !Task.isCancelled, gen == runGen else { return }
        guard !running, mode() != .off else { return }
        guard userInitiated || mode() == .alwaysUpToDate else { return }
        if !userInitiated, let p = currentPause() {
            paused = p
            return
        }
        paused = nil
        running = true
        defer { if gen == runGen { running = false } }
        let p = period
        publishSelected()
        let cap = userInitiated ? maxChatsPerUserCycle : maxChatsPerCycle
        let startAt = now()
        let picks = Array(order.reversed().filter { isDirty($0, p, startAt) }.prefix(cap))
        var stop = false
        var backfills = 0
        for chatID in picks {
            guard !stop, !Task.isCancelled, gen == runGen, mode() != .off, period == p,
                  threads[chatID] != nil else { break }
            let at = now()
            let cutoff = p.cutoff(now: at)
            working = chatID
            workingName = threads[chatID]?.name
            streamingText = nil
            // Longer periods: fetch older history once per period reach.
            if let backfill, backfills < maxBackfillsPerCycle, let t = threads[chatID],
               t.coveredSince.map({ $0 > cutoff }) ?? true,
               let oldest = t.messages.first.flatMap(CatchUpBound.date), oldest > cutoff
            {
                backfills += 1
                // The app's backfill runs its page reads detached at utility.
                let page = await backfill(chatID, cutoff)
                // Off, superseded or cancelled while paging: keep nothing.
                guard !Task.isCancelled, gen == runGen, mode() != .off else { break }
                let kept = CatchUpBound.messages(page.messages, period: .longest, now: at)
                if !kept.isEmpty {
                    merge(chatID: chatID, chatName: "", messages: kept)
                    let held = threads[chatID]?.messages ?? kept
                    flagMentions(in: held, chatID: chatID, chatName: threads[chatID]?.name ?? "")
                }
                // A truncated or failed read must not assert completeness:
                // without `complete` the next cycle pages again.
                if page.complete { threads[chatID]?.coveredSince = cutoff }
            }
            guard let t = threads[chatID] else { continue }
            let window = bounded(t, p, at)
            let key = summaryKey(chatID, p, window)
            let ctx = filterContext(chatID: chatID)
            let input = CatchUpPipeline.prepare(t.messages, period: p, ctx)
            guard !input.isEmpty else {
                // Only noise in this period: no summary for it.
                remove(chatID: chatID, from: p)
                threads[chatID]?.summarized[p] = Summarized(key: key, firstID: nil, lastID: nil,
                                                            prefixFingerprint: nil)
                continue
            }
            // Incremental only while every message behind the previous
            // summary is still inside the period AND byte-identical:
            // an edit or delete in the summarized prefix forces a full
            // re-read, never a fold onto stale text.
            let previous: OnDeviceCatchUpEngine.Previous? = {
                guard let s = t.summarized[p], let first = s.firstID, let last = s.lastID,
                      input.contains(where: { $0.id == first }),
                      let e = byPeriod[p]?.first(where: { $0.chatID == chatID }),
                      let want = s.prefixFingerprint,
                      prefixFingerprint(input, through: last) == want else { return nil }
                return .init(text: e.text, afterMessageID: last)
            }()
            let engine = OnDeviceCatchUpEngine(transport: transport)
            do {
                // Utility, not background: the request's QoS carries into
                // the system inference service, and background QoS starved
                // there under load (measured: 3 summaries took 216 s vs
                // ~7–11 s each at default; 0 of 15 arrivals summarized in
                // 404 s). Utility stays energy-efficient and still yields.
                //
                // The model call runs detached on the blocking executor,
                // so the cycle's own cancellation never reaches it alone:
                // forward it into the worker (the engine checks
                // cancellation at chunk boundaries, surfacing here as
                // CancellationError, which the stale-generation guard
                // below then keeps out of every cache and cursor).
                let worker = Task.blocking(priority: .utility) {
                    let raw = try await engine.summarize(messages: input, previous: previous) { [weak self] snapshot in
                        Task { @MainActor [weak self] in
                            guard let self, self.runGen == gen, self.working == chatID else { return }
                            if let s = self.streamingText, snapshot.count < s.count { return }
                            self.streamingText = snapshot
                        }
                    }
                    return CatchUpPipeline.refine(raw, ctx)
                }
                let text = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled, gen == runGen, mode() != .off else { break }
                apply(chatID: chatID, name: t.name, text: text, lastActivity: input.last?.timestamp ?? "", period: p)
                // Success only: a failed attempt must not record the
                // input as summarized, or a manual retry silently no-ops.
                threads[chatID]?.summarized[p] = Summarized(key: key, firstID: input.first?.id,
                                                            lastID: input.last?.id,
                                                            prefixFingerprint: inputFingerprint(input))
                summariesRun += 1
                lastError = nil
            } catch is CancellationError {
                break
            } catch let e as CatchUpError {
                guard !Task.isCancelled, gen == runGen, mode() != .off else { break }
                lastError = e.message
                // Availability problems stop the cycle (no retry spin);
                // a per-chat failure waits for that chat's next message.
                // Either way the input stays unsummarized, so a manual
                // retry re-runs it instead of silently no-op'ing.
                switch e {
                case .onDeviceFailed, .empty: break
                default: stop = true
                }
            } catch {
                guard !Task.isCancelled, gen == runGen, mode() != .off else { break }
                lastError = String(describing: error)
            }
        }
        // The launch handle belongs to the owner: a superseding launch
        // replaced it (and bumped the generation); only clear our own.
        if gen == runGen {
            cycleTask = nil
            cycleUserInitiated = false
        }
        // Stale (superseded or Off): leave every cursor and flag to the
        // newer generation; just park the UI slot this cycle owned.
        guard gen == runGen, mode() != .off else {
            working = nil
            workingName = nil
            streamingText = nil
            return
        }
        working = nil
        workingName = nil
        streamingText = nil
        if !stop, !picks.isEmpty || byPeriod[p] != nil { filledPeriods.insert(p) }
        hasRunOnce = true
        publishSelected()
        guard !stop else { return }
        if period != p {
            // The tab changed mid-cycle: fill the new one now.
            switch mode() {
            case .alwaysUpToDate: schedule(after: fillDelay)
            case .onClick: if pending > 0 { launch(userInitiated: true) }
            case .off: break
            }
        } else {
            schedule(after: debounce)
        }
    }

    /// In-place update (same id, same slot unless its activity moved).
    private func apply(chatID: String, name: String, text: String, lastActivity: String, period p: CatchUpPeriod) {
        let entry = Entry(chatID: chatID, chatName: name, text: text, updatedAt: Date(), lastActivity: lastActivity)
        var next = byPeriod[p] ?? []
        if let i = next.firstIndex(where: { $0.chatID == chatID }) { next[i] = entry } else { next.append(entry) }
        next.sort { $0.lastActivity > $1.lastActivity }
        byPeriod[p] = next
        if p == period, next != entries { entries = next }
    }

    private func remove(chatID: String, from p: CatchUpPeriod) {
        guard var list = byPeriod[p], list.contains(where: { $0.chatID == chatID }) else { return }
        list.removeAll { $0.chatID == chatID }
        byPeriod[p] = list
        if p == period { entries = list }
    }

    private func flagMentions(in messages: [ChatMessage], chatID: String, chatName: String) {
        // Replace, never just upsert: every caller passes the full held
        // thread, so a mention dropped by an edit or detag disappears
        // with it (an empty re-flag still clears this conversation).
        let found = CatchUpMentions.flag(messages, chatID: chatID, chatName: chatName,
                                         ownerMRI: ownerMRI(), ownerDisplayName: ownerDisplayName(),
                                         ownerTags: ownerTags())
        var next = allMentions
        next.removeAll { $0.chatID == chatID }
        next.append(contentsOf: found)
        next.sort { ($0.timestamp, $0.id) > ($1.timestamp, $1.id) }
        if next.count > Self.maxMentions * 4 { next.removeLast(next.count - Self.maxMentions * 4) }
        allMentions = next
        publishMentions(now())
    }

    /// Re-flag every held thread with the current tag set. Tag reads
    /// land after messages do, so mentions seen before the read would
    /// otherwise never gain their `.tag` kind.
    public func retag() {
        guard mode() != .off else { return }
        for (chatID, t) in threads { flagMentions(in: t.messages, chatID: chatID, chatName: t.name) }
    }

    // (Account-switch reset lives in the A4 `resetForAccount` above —
    // one implementation; the I9 duplicate was removed at merge.)
}
