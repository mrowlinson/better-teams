// CalendarStoreActions.swift — CALENDAR lane: day/month navigation,
// system time-zone changes, event details, RSVP, edit and Meet now on
// `CalendarWeekStore`. Live calls run on detached tasks (blocking
// Graph); demo (`localEdits`) applies everything in memory.
import Combine
import Foundation

/// Calendar calls past the week read (tests inject stubs).
public struct CalendarRunners: Sendable {
    public var detail: @Sendable (String) throws -> CalendarEventDetail
    /// `(event id, action)`: the id is an occurrence or a series master.
    public var respond: @Sendable (String, RSVPAction) throws -> Void
    public var update: @Sendable (String, CalendarEventPatch) throws -> MeetingItem
    /// Meet now: create a solo online meeting from now, `subject` named.
    public var meetNow: @Sendable (String) throws -> MeetingItem
    /// `(event id, recipients, comment)`.
    public var forward: @Sendable (String, [String], String) throws -> Void
    /// Remove an invitation from the user's own calendar (no response).
    public var remove: @Sendable (String) throws -> Void
    /// `(event id, attachment id)` → file bytes.
    public var attachment: @Sendable (String, String) throws -> Data
    /// `(addresses, from, to)` → free/busy.
    public var schedule: @Sendable ([String], Date, Date) throws -> [CalendarFreeBusy]
    public var categories: @Sendable () throws -> [CalendarCategory]
    /// A full new event (Duplicate: attendees, location, body kept).
    public var create: @Sendable (CalendarEventDraft) throws -> MeetingItem
    /// `WebinarDraft` → draft webinar id.
    public var webinar: @Sendable (WebinarDraft) throws -> String
    /// `(webinar id, patch)` → configure the draft webinar.
    public var updateWebinar: @Sendable (String, WebinarPatch) throws -> Void
    /// `webinar id` → its registrants.
    public var webinarRegistrations: @Sendable (String) throws -> [WebinarRegistrant]
    /// `(series master id, from, to)` → the series' occurrences.
    public var instances: @Sendable (String, Date, Date) throws -> [MeetingItem]
    /// Extra mailbox calendars (overlay sources, read-only).
    public var calendars: @Sendable () throws -> [CalendarFeed]
    /// `(calendar id, from, to)` → that calendar's events (read-only).
    public var calendarRange: @Sendable (String, Date, Date) throws -> [MeetingItem]
    /// `(team id, channel id, subject, start, end, join URL?)` → channel post.
    public var announce: @Sendable (String, String, String, Date, Date, String?) throws -> Void
    /// `meeting` → lobby + presenter choice (middle tier, read-back).
    public var meetingOptions: @Sendable (MeetingItem) throws -> MeetingOptionsReader.Selection
    /// `(meeting, lobby, presenters)` → saved choice (middle tier, read-back).
    public var setMeetingOptions: @Sendable (MeetingItem, MeetingLobbyBypass, MeetingPresenters) throws
        -> MeetingOptionsReader.Selection

    public static let unsupported: @Sendable () -> Error = { CoreCallError.failed("calendar: not available") }

    public init(
        detail: @escaping @Sendable (String) throws -> CalendarEventDetail,
        respond: @escaping @Sendable (String, RSVPAction) throws -> Void,
        update: @escaping @Sendable (String, CalendarEventPatch) throws -> MeetingItem,
        meetNow: @escaping @Sendable (String) throws -> MeetingItem,
        forward: @escaping @Sendable (String, [String], String) throws -> Void = { _, _, _ in throw unsupported() },
        remove: @escaping @Sendable (String) throws -> Void = { _ in throw unsupported() },
        attachment: @escaping @Sendable (String, String) throws -> Data = { _, _ in throw unsupported() },
        schedule: @escaping @Sendable ([String], Date, Date) throws -> [CalendarFreeBusy] = { _, _, _ in throw unsupported() },
        categories: @escaping @Sendable () throws -> [CalendarCategory] = { throw unsupported() },
        create: @escaping @Sendable (CalendarEventDraft) throws -> MeetingItem = { _ in throw unsupported() },
        webinar: @escaping @Sendable (WebinarDraft) throws -> String = { _ in throw unsupported() },
        updateWebinar: @escaping @Sendable (String, WebinarPatch) throws -> Void = { _, _ in throw unsupported() },
        webinarRegistrations: @escaping @Sendable (String) throws -> [WebinarRegistrant] = { _ in throw unsupported() },
        instances: @escaping @Sendable (String, Date, Date) throws -> [MeetingItem] = { _, _, _ in throw unsupported() },
        calendars: @escaping @Sendable () throws -> [CalendarFeed] = { throw unsupported() },
        calendarRange: @escaping @Sendable (String, Date, Date) throws -> [MeetingItem] = { _, _, _ in throw unsupported() },
        announce: @escaping @Sendable (String, String, String, Date, Date, String?) throws -> Void = { _, _, _, _, _, _ in throw unsupported() },
        meetingOptions: @escaping @Sendable (MeetingItem) throws -> MeetingOptionsReader.Selection = { _ in throw unsupported() },
        setMeetingOptions: @escaping @Sendable (MeetingItem, MeetingLobbyBypass, MeetingPresenters) throws
            -> MeetingOptionsReader.Selection = { _, _, _ in throw unsupported() }
    ) {
        self.detail = detail
        self.respond = respond
        self.update = update
        self.meetNow = meetNow
        self.forward = forward
        self.remove = remove
        self.attachment = attachment
        self.schedule = schedule
        self.categories = categories
        self.create = create
        self.webinar = webinar
        self.updateWebinar = updateWebinar
        self.webinarRegistrations = webinarRegistrations
        self.instances = instances
        self.calendars = calendars
        self.calendarRange = calendarRange
        self.announce = announce
        self.meetingOptions = meetingOptions
        self.setMeetingOptions = setMeetingOptions
    }

    /// Signed-in profile over Graph.
    public static var production: CalendarRunners {
        CalendarRunners(
            detail: { try CalendarGraph.production().detail(id: $0) },
            respond: { try CalendarGraph.production().respond(id: $0, action: $1) },
            update: { try CalendarGraph.production().update(id: $0, patch: $1) },
            meetNow: { subject in
                let now = Date()
                return try CalendarGraph.production().create(
                    subject: subject, start: now, end: now.addingTimeInterval(3600), online: true)
            },
            forward: { try CalendarGraph.production().forward(id: $0, to: $1, comment: $2) },
            remove: { try CalendarGraph.production().delete(id: $0) },
            attachment: { try CalendarGraph.production().attachment(eventID: $0, attachmentID: $1) },
            schedule: { try CalendarGraph.production().schedule(for: $0, from: $1, to: $2) },
            categories: { try CalendarGraph.production().masterCategories() },
            create: { try CalendarGraph.production().create($0) },
            webinar: {
                try CalendarGraph.production().createWebinar(
                    title: $0.title, start: $0.start, end: $0.end,
                    audience: $0.audience.rawValue, description: $0.description)
            },
            updateWebinar: { try CalendarGraph.production().updateWebinar(id: $0, patch: $1) },
            webinarRegistrations: { try CalendarGraph.production().listRegistrations(webinarID: $0) },
            instances: { try CalendarGraph.production().instances(seriesID: $0, from: $1, to: $2) },
            calendars: { try CalendarGraph.production().calendars() },
            calendarRange: { try CalendarGraph.production().calendarRange(id: $0, from: $1, to: $2) },
            announce: { try CalendarGraph.production().announceChannelMeeting(
                teamID: $0, channelID: $1, subject: $2, start: $3, end: $4, joinURL: $5) },
            meetingOptions: { try MeetingOptionsReader.load(meeting: $0) },
            setMeetingOptions: { try MeetingOptionsReader.save(meeting: $0, lobby: $1, presenters: $2) })
    }

    /// New-meeting sheet over Graph (`start`/`end` local datetimes in `tz`).
    /// Graph event create has no idempotent-create affordance, so the key
    /// is accepted at the seam (mocks/tests assert it) and client-side
    /// guards — one open submission, post-only retry — prevent duplicates.
    public static let graphSchedule: CalendarWeekStore.ScheduleRunner = { subject, start, end, tz, online, _ in
        guard let s = CalendarTime.instant(start, zone: tz), let e = CalendarTime.instant(end, zone: tz) else {
            throw CoreCallError.failed("calendar: bad meeting time")
        }
        return CalEventResult(
            ok: true, event: try CalendarGraph.production().create(subject: subject, start: s, end: e, online: online))
    }

    public static let graphCancel: CalendarWeekStore.CancelRunner = { id in
        try CalendarGraph.production().delete(id: id)
        return CalCancelResult(ok: true, id: id)
    }
}

extension CalendarWeekStore {
    // MARK: day / week / month navigation

    public enum Span: Sendable { case day, week, month }

    /// `"yyyy-MM-dd"` of `date` in the display zone.
    public func dayKey(_ date: Date) -> String { dayKeyFormatter.string(from: date) }

    /// `"yyyy-MM-dd"` → local midnight.
    public func date(forKey key: String) -> Date? {
        dayKeyFormatter.date(from: key).map { calendar.startOfDay(for: $0) }
    }

    /// The day the Day view shows: the focus day once its week is on
    /// screen, else the nearest day of the week still shown (no blank
    /// column while the new week loads).
    public var dayViewKey: String {
        let keys = dayKeys
        let k = dayKey(focusDay)
        if keys.contains(k) { return k }
        guard let first = keys.first, let last = keys.last else { return k }
        return k < first ? first : last
    }

    /// Rows for `key` (all-day first, then by start).
    public func rows(on key: String, from rows: [MeetingItem]? = nil) -> [MeetingItem] {
        CalWeek.bucket(rows ?? meetings, keys: [key]).first ?? []
    }

    /// Move by one day / week / month (`n` steps).
    public func step(_ span: Span, by n: Int) {
        switch span {
        case .day:
            jump(to: calendar.date(byAdding: .day, value: n, to: focusDay) ?? focusDay, span: .day)
        case .week:
            jump(to: calendar.date(byAdding: .day, value: 7 * n, to: focusDay) ?? focusDay, span: .week)
        case .month:
            let first = calendar.date(from: calendar.dateComponents([.year, .month], from: focusDay)) ?? focusDay
            jump(to: calendar.date(byAdding: .month, value: n, to: first) ?? first, span: .month)
        }
    }

    /// Show `date` (Today, the date picker, a month-day click).
    public func jump(to date: Date, span: Span) {
        focusDay = calendar.startOfDay(for: date)
        if span == .month {
            showMonth(containing: focusDay)
        } else {
            showWeek(containing: focusDay)
        }
    }

    /// Week starts covering the month that contains `date`.
    func monthGrid(containing date: Date) -> (first: Date, gridStart: Date, weeks: [Date]) {
        let first = calendar.date(from: calendar.dateComponents([.year, .month], from: date)) ?? date
        let gridStart = calendar.startOfDay(for: CalWeek.startOfWeek(containing: first, calendar: calendar))
        let next = calendar.date(byAdding: .month, value: 1, to: first) ?? first
        var weeks: [Date] = []
        var w = gridStart
        while w < next, weeks.count < 6 {
            weeks.append(w)
            w = calendar.date(byAdding: .day, value: 7, to: w) ?? next
        }
        return (first, gridStart, weeks)
    }

    /// Grid day keys of the month shown (`monthWeeks` × 7).
    public var monthDayKeys: [String] {
        (0 ..< monthWeeks * 7).map { dayKey(calendar.date(byAdding: .day, value: $0, to: monthGridStart) ?? monthGridStart) }
    }

    /// Retry the requested month (the month-grid's Try Again).
    /// Falls back to the focused day when no month was requested.
    public func retryMonth() {
        showMonth(containing: requestedMonthStart ?? focusDay)
    }

    /// Show the month containing `date`: its weeks from cache at once,
    /// missing or stale weeks fetched behind the month on screen (the
    /// last complete month stays until the new one lands whole).
    /// Neighbor months prefetch afterwards.
    public func showMonth(containing date: Date) {
        let grid = monthGrid(containing: date)
        requestedMonthStart = grid.first
        monthGeneration &+= 1
        let generation = monthGeneration
        let account = accountID
        let keys = grid.weeks.map(key)
        // Requested-month completeness and per-week freshness are
        // tracked independently: cached weeks older than `weekFreshness`
        // always revalidate (a loaded month never blocks revalidation).
        let missing = keys.filter { k in
            guard let hit = weekCache[k] else { return true }
            return Date().timeIntervalSince(hit.at) > Self.weekFreshness
        }
        if missing.isEmpty {
            monthMissingWeeks = []
            monthError = nil
            // A superseded fetch may still be in flight for an older
            // request; nothing loads for this one anymore.
            isLoadingMonth = false
            applyMonth(grid)
            prefetchNeighborMonths(of: grid.first)
            return
        }
        isLoadingMonth = true
        let fetcher = weekFetcher
        Task {
            let fetched = await Self.fetchWeeks(missing, fetcher: fetcher)
            guard generation == monthGeneration, account == accountID else { return }
            for (k, resp) in fetched { weekCache[k] = (resp, Date()) }
            if !fetched.isEmpty { saveSnapshot() }
            isLoadingMonth = false
            let stillMissing = grid.weeks.filter { weekCache[key($0)] == nil }
            if !stillMissing.isEmpty {
                // Explicit partial: keep the last complete month on
                // screen (missing weeks are never painted empty); the
                // failure, its weeks, and the retry are all surfaced.
                monthMissingWeeks = stillMissing
                monthError = "Couldn't load this month"
                if !monthLoaded {
                    state = .error("Couldn't load this month")
                }
            } else {
                monthMissingWeeks = []
                monthError = nil
                applyMonth(grid)
            }
            prefetchNeighborMonths(of: grid.first)
        }
    }

    private func applyMonth(_ grid: (first: Date, gridStart: Date, weeks: [Date])) {
        var seen = Set<String>()
        var rows: [MeetingItem] = []
        for w in grid.weeks {
            for m in weekCache[key(w)]?.response.meetings ?? [] where seen.insert(m.id).inserted {
                rows.append(m)
            }
        }
        monthStart = grid.first
        monthGridStart = grid.gridStart
        monthWeeks = grid.weeks.count
        monthMeetings = rows
        monthLoaded = true
        if case .error = state, !rows.isEmpty { state = .loaded }
        refreshMonthOverlay()
    }

    private func prefetchNeighborMonths(of first: Date) {
        guard prefetchesAdjacentWeeks || localEdits else { return }
        let account = accountID
        for n in [-1, 1] {
            guard let d = calendar.date(byAdding: .month, value: n, to: first) else { continue }
            let keys = monthGrid(containing: d).weeks.map(key).filter { weekCache[$0] == nil }
            let fresh = keys.filter { prefetching.insert($0).inserted }
            guard !fresh.isEmpty else { continue }
            let fetcher = weekFetcher
            Task {
                let fetched = await Self.fetchWeeks(fresh, fetcher: fetcher)
                for k in fresh { prefetching.remove(k) }
                guard account == accountID else { return }
                for (k, resp) in fetched where weekCache[k] == nil { weekCache[k] = (resp, Date()) }
                if !fetched.isEmpty { saveSnapshot() }
            }
        }
    }

    nonisolated static func fetchWeeks(_ keys: [Int64], fetcher: @escaping WeekFetcher) async -> [Int64: CalWeekResponse] {
        await withTaskGroup(of: (Int64, CalWeekResponse?).self) { group in
            for k in keys {
                group.addTask { (k, try? await Task.blocking { try fetcher(k) }.value) }
            }
            var out: [Int64: CalWeekResponse] = [:]
            for await (k, r) in group { if let r { out[k] = r } }
            return out
        }
    }

    // MARK: time zone

    func observeTimeZone() {
        timeZoneObserver = NotificationCenter.default
            .publisher(for: .NSSystemTimeZoneDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    NSTimeZone.resetSystemTimeZone()
                    self?.applyTimeZone(TimeZone.current)
                }
            }
    }

    /// Re-show everything in `tz`: rows re-derive their wall clock from
    /// their UTC instants at once (no blank), the day/week/month frames
    /// keep their calendar dates, and the shown range refetches behind.
    public func applyTimeZone(_ tz: TimeZone) {
        guard tz.identifier != calendar.timeZone.identifier else { return }
        let old = calendar
        func rebase(_ d: Date) -> Date {
            let p = old.dateComponents([.year, .month, .day], from: d)
            var c = calendar
            c.timeZone = tz
            return c.date(from: p) ?? d
        }
        let focus = rebase(focusDay), month = rebase(monthStart), week = rebase(weekStart)
        calendar.timeZone = tz
        dayKeyFormatter.timeZone = tz
        meetings = meetings.map { CalendarTime.localize($0, to: tz) }
        monthMeetings = monthMeetings.map { CalendarTime.localize($0, to: tz) }
        details = details.mapValues { d in
            var d = d
            d.event = CalendarTime.localize(d.event, to: tz)
            return d
        }
        // Week keys are local midnights: every cached week moved.
        weekCache = [:]
        focusDay = focus
        monthStart = month
        monthGridStart = monthGrid(containing: month).gridStart
        // The shown week keeps its calendar dates (rebase, not the focus
        // day's week: the focus day can sit outside the shown week).
        let target = calendar.startOfDay(for: CalWeek.startOfWeek(containing: week, calendar: calendar))
        weekStart = target
        pendingWeekStart = target
        Task { await fetch(target, behind: true) }
        if monthLoaded {
            monthLoaded = false
            showMonth(containing: month)
        }
    }

    // MARK: rows

    /// The row for `id` wherever it is shown (overlay rows included:
    /// their details open read-only).
    public func row(id: String) -> MeetingItem? {
        if let m = meetings.first(where: { $0.id == id }) { return m }
        if let m = monthMeetings.first(where: { $0.id == id }) { return m }
        if let m = details[id]?.event { return m }
        if let m = seriesInstances.values.lazy.flatMap({ $0 }).first(where: { $0.id == id }) { return m }
        if let m = overlayMeetings.values.lazy.flatMap({ $0 }).first(where: { $0.id == id }) { return m }
        return overlayMonthMeetings.values.lazy.flatMap({ $0 }).first(where: { $0.id == id })
    }

    /// The overlaid calendar holding `id` (nil = own calendar data).
    public func overlayCalendarID(for id: String) -> String? {
        overlayMeetings.first { $0.value.contains { $0.id == id } }?.key
            ?? overlayMonthMeetings.first { $0.value.contains { $0.id == id } }?.key
    }

    /// Apply `change` to every shown/cached copy of rows matching `match`
    /// (nil result removes the row): the week grid, the month grid, every
    /// cached week, the detail rows, and the series-occurrence lists.
    func mutateRows(_ match: (MeetingItem) -> Bool, _ change: (MeetingItem) -> MeetingItem?) {
        func apply(_ rows: [MeetingItem]) -> [MeetingItem] {
            rows.compactMap { match($0) ? change($0) : $0 }
        }
        meetings = apply(meetings)
        monthMeetings = apply(monthMeetings)
        for (k, w) in weekCache {
            weekCache[k] = (CalWeekResponse(ok: w.response.ok, weekStart: w.response.weekStart, days: w.response.days,
                                            meetings: apply(w.response.meetings)), w.at)
        }
        for (master, rows) in seriesInstances {
            let kept = apply(rows)
            if kept.isEmpty {
                seriesInstances[master] = nil
            } else {
                seriesInstances[master] = kept
            }
        }
        for (id, d) in details where match(d.event) {
            if let changed = change(d.event) {
                details[id]?.event = changed
            } else {
                details[id] = nil
            }
        }
        if state == .loaded, meetings.isEmpty { state = .empty }
    }

    // MARK: per-entity failure restore (review-cal1 C4)

    /// One row's copies for a single entity id: restoring these — and
    /// only these — on failure can never erase an unrelated concurrent
    /// edit the way whole-collection rollback did.
    struct EntitySnapshot {
        struct Slot {
            var index: Int
            var prior: MeetingItem
        }
        var meetings: [Slot] = []
        var monthMeetings: [Slot] = []
        var weekCache: [Int64: [Slot]] = [:]
        var seriesInstances: [String: [Slot]] = [:]
        /// Full prior detail per touched key (a whole value: the
        /// failing op must not drop a concurrently refetched body).
        var details: [String: CalendarEventDetail] = [:]
        var stateBefore: MeetingsState = .loading
    }

    /// Capture every current copy of the row(s) with `id`.
    func snapshotEntity(id: String) -> EntitySnapshot {
        snapshotEntity(matching: { $0.id == id })
    }

    /// Capture every current copy of the row(s) matching `match`
    /// (one id, or a series master plus its occurrences).
    func snapshotEntity(matching match: (MeetingItem) -> Bool) -> EntitySnapshot {
        var snap = EntitySnapshot(stateBefore: state)
        snap.meetings = meetings.enumerated().compactMap {
            match($0.element) ? EntitySnapshot.Slot(index: $0.offset, prior: $0.element) : nil
        }
        snap.monthMeetings = monthMeetings.enumerated().compactMap {
            match($0.element) ? EntitySnapshot.Slot(index: $0.offset, prior: $0.element) : nil
        }
        for (k, w) in weekCache {
            let slots = w.response.meetings.enumerated().compactMap {
                match($0.element) ? EntitySnapshot.Slot(index: $0.offset, prior: $0.element) : nil
            }
            if !slots.isEmpty { snap.weekCache[k] = slots }
        }
        for (master, rows) in seriesInstances {
            let slots = rows.enumerated().compactMap {
                match($0.element) ? EntitySnapshot.Slot(index: $0.offset, prior: $0.element) : nil
            }
            if !slots.isEmpty { snap.seriesInstances[master] = slots }
        }
        for (key, d) in details where match(d.event) {
            snap.details[key] = d
        }
        return snap
    }

    /// Restore one entity's saved copies after its own write failed.
    /// Each copy is restored only when it still holds exactly the
    /// value this op wrote (compare-and-swap on the optimistic value):
    /// a copy a concurrent edit has since touched keeps the newer
    /// value. Removed rows come back only into collections that still
    /// lack them (a concurrent re-fetch wins over resurrection).
    /// Returns the post-mutation `state` for the caller to reconcile.
    @discardableResult
    func restoreEntity(
        _ snap: EntitySnapshot, id: String,
        change: (MeetingItem) -> MeetingItem?
    ) -> MeetingsState {
        restoreEntity(snap, change: change)
    }

    /// Match-based restore: slot identity comes from each saved prior,
    /// so a series snapshot (master plus occurrences) restores per row.
    @discardableResult
    func restoreEntity(
        _ snap: EntitySnapshot,
        change: (MeetingItem) -> MeetingItem?
    ) -> MeetingsState {
        func restoreArray(
            _ rows: [MeetingItem], _ saved: [EntitySnapshot.Slot]
        ) -> [MeetingItem] {
            var out = rows
            for s in saved {
                if let expected = change(s.prior) {
                    if let i = out.firstIndex(where: { $0.id == s.prior.id }),
                       out[i] == expected {
                        out[i] = s.prior
                    }
                } else if out.firstIndex(where: { $0.id == s.prior.id }) == nil {
                    out.insert(s.prior, at: min(s.index, out.count))
                }
            }
            return out
        }
        meetings = restoreArray(meetings, snap.meetings)
        monthMeetings = restoreArray(monthMeetings, snap.monthMeetings)
        for (k, slots) in snap.weekCache {
            if let w = weekCache[k] {
                weekCache[k] = (
                    response: CalWeekResponse(
                        ok: w.response.ok, weekStart: w.response.weekStart,
                        days: w.response.days,
                        meetings: restoreArray(w.response.meetings, slots)),
                    at: w.at)
            }
        }
        for (master, slots) in snap.seriesInstances {
            let restored = restoreArray(seriesInstances[master] ?? [], slots)
            if restored.isEmpty {
                seriesInstances[master] = nil
            } else {
                seriesInstances[master] = restored
            }
        }
        for (key, prior) in snap.details {
            if let expected = change(prior.event) {
                if let cur = details[key]?.event, cur == expected {
                    details[key]?.event = prior.event
                }
            } else if details[key] == nil {
                details[key] = prior
            }
        }
        let stateAfterMutation = state
        if stateAfterMutation == .loaded, meetings.isEmpty { state = .empty }
        return stateAfterMutation
    }

    // MARK: details

    /// Read `id`'s details once (body, attachments, fresh responses).
    /// Overlay rows (read-only second calendars) carry their fields in
    /// the row: the card renders from it, no per-event fetch.
    public func loadDetail(id: String, force: Bool = false) {
        guard force || details[id] == nil, !detailLoading.contains(id) else { return }
        if overlayCalendarID(for: id) != nil {
            if let row = row(id: id) { details[id] = CalendarEventDetail(event: row) }
            return
        }
        if localEdits {
            if let gate = demoGate, let row = row(id: id) ?? CalendarDemo.seriesMaster(id, from: meetings + monthMeetings) {
                details[id] = CalendarDemo.detail(gate, for: row)
            } else if let row = row(id: id) {
                details[id] = CalendarEventDetail(event: row)
            }
            return
        }
        detailLoading.insert(id)
        detailErrors[id] = nil
        let runner = runners.detail
        let account = accountID
        Task {
            let result: Result<CalendarEventDetail, Error>
            do {
                result = .success(try await Task.blocking { try runner(id) }.value)
            } catch {
                result = .failure(error)
            }
            detailLoading.remove(id)
            // A completion that lands after an account switch is
            // dropped: neither the detail cache, the grid rows, nor the
            // error map may absorb another mailbox's read.
            guard account == accountID else { return }
            switch result {
            case .success(let d):
                details[id] = d
                // Fresh responses/fields flow back into the grid rows.
                mutateRows({ $0.id == id }, { _ in d.event })
            case .failure(let e):
                detailErrors[id] = Self.message(for: e)
            }
        }
    }

    /// False in demo: local data has no event beyond the loaded rows.
    public var canResolveEventsByID: Bool { !localEdits }

    /// Make the event `id` resolvable by `row(id:)` when a link names an
    /// event that is not in any loaded range: one read-only GET of the
    /// event by id (the same read the details sheet makes). True when the
    /// row is available afterwards; false when the read fails or in demo.
    /// Never writes.
    public func resolveEvent(id: String) async -> Bool {
        if row(id: id) != nil { return true }
        if localEdits { return false }
        let runner = runners.detail
        let account = accountID
        do {
            let d = try await Task.blocking { try runner(id) }.value
            guard account == accountID else { return false }
            details[id] = d
            return true
        } catch {
            return false
        }
    }

    // MARK: RSVP

    /// Accept / tentative / decline `row` (or its whole series). The
    /// rows update at once — the response, show-as, and the signed-in
    /// attendee's own row, so Tracking and "Your response" agree; a
    /// decline removes them (Outlook drops declined events from the
    /// calendar). A failure rolls back only this entity's copies, in
    /// this mailbox, leaving concurrent edits of other rows alone.
    public func respond(to row: MeetingItem, _ action: RSVPAction, series: Bool = false) {
        guard respondingID == nil, !row.isOrganizer else { return }
        guard overlayCalendarID(for: row.id) == nil else {
            rsvpError = Self.readOnlyOverlayMessage
            return
        }
        let master = row.info?.seriesMasterID
        let target = series ? (master ?? row.id) : row.id
        let match: (MeetingItem) -> Bool = series && master != nil
            ? { $0.info?.seriesMasterID == master || $0.id == row.id }
            : { $0.id == row.id }
        // B10 initiation binding for the failure path below: A's saved
        // snapshot must never be restored over B's rows, and A's error
        // must not surface under B.
        let account = accountID
        let snap = snapshotEntity(matching: match)
        let change: (MeetingItem) -> MeetingItem? = { m in
            guard action != .decline else { return nil }
            var m = m
            m.info?.myResponse = action.response
            m.info?.showAs = action == .tentativelyAccept ? "tentative" : "busy"
            if var info = m.info {
                info.attendees = info.attendees.map { a in
                    guard a.isMe else { return a }
                    return EventAttendee(name: a.name, email: a.email, type: a.type,
                                         response: action.response, isMe: true)
                }
                m.info = info
            }
            return m
        }
        mutateRows(match, change)
        let stateAfterMutation = state
        rsvpError = nil
        if localEdits { return }
        respondingID = row.id
        let runner = runners.respond
        Task {
            do {
                try await Task.blocking { try runner(target, action) }.value
            } catch {
                // B10 stale failure: leave B's rows and error state
                // alone; the in-flight marker still clears (the op is
                // over). Same-mailbox failure rolls back only this
                // entity's copies, never unrelated concurrent edits.
                guard account == accountID else { respondingID = nil; return }
                _ = restoreEntity(snap, change: change)
                if state == stateAfterMutation { state = snap.stateBefore }
                rsvpError = Self.message(for: error)
            }
            respondingID = nil
        }
    }

    // MARK: edit

    /// Edit `row` (organizer). `series`: the change goes to the series
    /// master (title/location only; times stay per occurrence).
    @discardableResult
    public func update(_ row: MeetingItem, patch: CalendarEventPatch, series: Bool = false) async -> Bool {
        guard row.isOrganizer, !patch.isEmpty, !updating else { return false }
        // B10 store-level mutability: overlaid-calendar rows are
        // read-only. Every sibling write path refuses them; update() is
        // no exception — an organizer write here would PATCH the wrong
        // mailbox.
        guard overlayCalendarID(for: row.id) == nil else {
            updateError = Self.readOnlyOverlayMessage
            return false
        }
        // B10 initiation binding: the mailbox that initiated this op.
        // A switch mid-flight must not apply A's server read-back under
        // B (the request itself is id-addressed and fails closed
        // cross-mailbox; only local application is gated here).
        let account = accountID
        if let s = patch.start, let e = patch.end, e <= s {
            updateError = "End must be after start"
            return false
        }
        if let s = patch.subject, s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updateError = "Title is required"
            return false
        }
        let master = row.info?.seriesMasterID
        let seriesWide = series && master != nil
        var patch = patch
        if seriesWide { patch.start = nil; patch.end = nil }
        updateError = nil
        if localEdits {
            let p = patch
            mutateRows({ seriesWide ? $0.info?.seriesMasterID == master : $0.id == row.id }) { p.applied(to: $0) }
            return true
        }
        updating = true
        defer { updating = false }
        let runner = runners.update
        let target = seriesWide ? master! : row.id
        let sent = patch
        do {
            let updated = try await Task.blocking { try runner(target, sent) }.value
            // B10: stale completion — the write landed (or failed closed
            // server-side); report that, but never apply A's read-back
            // under B.
            guard account == accountID else { return true }
            if seriesWide {
                mutateRows({ $0.info?.seriesMasterID == master }) { sent.applied(to: $0) }
            } else {
                mutateRows({ $0.id == row.id }, { _ in updated })
            }
            return true
        } catch {
            guard account == accountID else { return false }
            updateError = Self.message(for: error)
            return false
        }
    }

    public func clearUpdateError() { updateError = nil }

    // MARK: meeting options (lobby + presenters, middle tier)

    /// Load the lobby + presenter choice for `row` (organizer online
    /// meetings with a Teams link only; overlay rows stay read-only).
    public func loadOptions(_ row: MeetingItem) {
        guard row.isOrganizer, row.joinURL != nil,
              overlayCalendarID(for: row.id) == nil else { return }
        guard optionsSelections[row.id] == nil, !optionsLoading.contains(row.id) else { return }
        if localEdits {
            optionsSelections[row.id] = MeetingOptionsReader.Selection(
                lobby: .everyone, presenters: .everyone)
            return
        }
        optionsLoading.insert(row.id)
        optionsError = nil
        let runner = runners.meetingOptions
        let account = accountID
        Task {
            do {
                let sel = try await Task.blocking { try runner(row) }.value
                guard account == accountID else { optionsLoading.remove(row.id); return }
                optionsSelections[row.id] = sel
            } catch {
                guard account == accountID else { optionsLoading.remove(row.id); return }
                optionsError = Self.message(for: error)
            }
            optionsLoading.remove(row.id)
        }
    }

    /// Save the lobby + presenter choice for `row` (organizer only);
    /// returns the server read-back, or nil with `optionsError` set.
    @discardableResult
    public func saveOptions(_ row: MeetingItem, lobby: MeetingLobbyBypass,
                            presenters: MeetingPresenters) async -> MeetingOptionsReader.Selection? {
        guard row.isOrganizer, overlayCalendarID(for: row.id) == nil,
              savingOptionsID == nil else { return nil }
        // "Specific people" names no one: the middle-tier write carries
        // only the presenter enum, and no UI collects presenter
        // identities. Refuse a NEW choice of it rather than post a
        // choice the server cannot honor as shown; echoing the server's
        // own current value back alongside a lobby change is a no-op.
        guard presenters != .specific || optionsSelections[row.id]?.presenters == .specific else {
            optionsError = "“Specific people” needs presenter names this app doesn’t collect yet — pick another option"
            return nil
        }
        // B10 initiation binding: a switch mid-flight drops the
        // read-back and the error instead of applying them under B.
        let account = accountID
        optionsError = nil
        if localEdits {
            let sel = MeetingOptionsReader.Selection(lobby: lobby, presenters: presenters)
            optionsSelections[row.id] = sel
            return sel
        }
        savingOptionsID = row.id
        defer { savingOptionsID = nil }
        let runner = runners.setMeetingOptions
        do {
            let sel = try await Task.blocking { try runner(row, lobby, presenters) }.value
            guard account == accountID else { return nil }
            optionsSelections[row.id] = sel
            return sel
        } catch {
            guard account == accountID else { return nil }
            optionsError = Self.message(for: error)
            return nil
        }
    }

    public func clearOptionsError() { optionsError = nil }

    // MARK: Meet now

    /// Create an online meeting starting now (only the signed-in user
    /// invited). Returns the created row (with its join link), or nil
    /// with `meetNowError` set.
    public func meetNow(subject: String) async -> MeetingItem? {
        let name = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            meetNowError = "Meeting name is required"
            return nil
        }
        guard !meetingNow else { return nil }
        meetNowError = nil
        // B10 initiation binding: /me POSTs execute under the ambient
        // profile, so a switch between initiation and execution creates
        // the meeting in the wrong mailbox. A stale completion is
        // compensated (deleted under the profile that owns it) and never
        // inserted locally.
        let account = accountID
        let created: MeetingItem
        if localEdits {
            meetNowCount += 1
            let now = Date()
            let id = (demoGate != nil ? "demo-cal-now-" : "local-now-") + "\(meetNowCount)"
            created = MeetingItem(
                meetingId: id, subject: name,
                start: CalendarTime.wallClock(now, in: calendar.timeZone),
                end: CalendarTime.wallClock(now.addingTimeInterval(3600), in: calendar.timeZone),
                joinURL: "https://teams.microsoft.com/l/meetup-join/19:meeting_\(id)@thread.v2/0",
                organizer: demoGate != nil ? CalendarDemo.owner : nil,
                organizerEmail: demoGate != nil ? CalendarDemo.ownerEmail : nil,
                isOrganizer: true, isOnline: true,
                info: CalendarEventInfo(myResponse: .organizer, showAs: "busy"))
        } else {
            meetingNow = true
            defer { meetingNow = false }
            let runner = runners.meetNow
            let account = accountID
            do {
                created = try await Task.blocking { try runner(name) }.value
            } catch {
                guard account == accountID else { return nil }
                meetNowError = Self.message(for: error)
                return nil
            }
            guard account == accountID else {
                await Self.compensateStaleCreate(created, remove: runners.remove)
                return nil
            }
        }
        insert(created)
        return created
    }

    public func clearMeetNowError() { meetNowError = nil }

    /// B10: a row created in the wrong mailbox after an account switch
    /// mid-flight is deleted under the profile that owns it (the
    /// creating profile: id-addressed deletes resolve correctly there).
    /// Best-effort — a failed compensation still never inserts the row
    /// locally, so the wrong mailbox is never presented as ours.
    static func compensateStaleCreate(
        _ row: MeetingItem, remove: @escaping @Sendable (String) throws -> Void
    ) async {
        print("[calendar] stale create after account switch: removing \(row.id)")
        await Task.blocking { _ = try? remove(row.id) }.value
    }

    /// Add a created row to the week/month shown and the week cache.
    /// False when the row has no placeable date (the caller keeps the
    /// old visible-append so a created event is never silently lost).
    @discardableResult
    func insert(_ row: MeetingItem) -> Bool {
        guard let k = CalWeek.dayKey(of: row), let day = date(forKey: k) else { return false }
        let wk = key(calendar.startOfDay(for: CalWeek.startOfWeek(containing: day, calendar: calendar)))
        if wk == key(weekStart) {
            meetings.append(row)
            if state == .empty { state = .loaded }
        }
        if let w = weekCache[wk] {
            weekCache[wk] = (CalWeekResponse(ok: true, weekStart: wk, days: 7, meetings: w.response.meetings + [row]), w.at)
        }
        if monthLoaded, monthDayKeys.contains(k) { monthMeetings.append(row) }
        return true
    }
}
