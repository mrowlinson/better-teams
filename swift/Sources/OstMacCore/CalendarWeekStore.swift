// CalendarWeekStore.swift — B1 calendar lane: week-grid state + schedule
// + cancel. Mirror of MeetingsViewModel seams: default runners call
// RustCore (blocking FFI) on detached tasks; tests inject mocks.
// `localEdits` (demo hosting) applies schedule/cancel in memory.
// Weeks are cached and (live) the weeks either side prefetched; paging
// to a cached week shows it at once, an uncached one keeps the week on
// screen — header and rows together — behind a spinner
// (`isLoadingWeek`) until the new week lands (CALWEEK, like Shifts LEFT2).
import Combine
import Foundation

/// A Teams channel chosen as a new meeting's channel ("schedule in a
/// channel": the event is created on the organizer calendar and
/// announced in the channel).
public struct ChannelTarget: Sendable, Hashable {
    public var teamID: String
    public var channelID: String
    public var teamName: String
    public var channelName: String

    public init(teamID: String, channelID: String, teamName: String, channelName: String) {
        self.teamID = teamID
        self.channelID = channelID
        self.teamName = teamName
        self.channelName = channelName
    }
}

/// A created event whose channel announcement still has to land: the
/// post-only retry replays exactly this (event, channel, zone).
public struct PendingChannelPost: Sendable, Equatable {
    public var event: MeetingItem
    public var channel: ChannelTarget
    /// IANA zone the wall-clock start/end were submitted in.
    public var timeZone: String

    public init(event: MeetingItem, channel: ChannelTarget, timeZone: String) {
        self.event = event
        self.channel = channel
        self.timeZone = timeZone
    }
}

/// Week-grid state machine + schedule/cancel flows for one week window.
@MainActor
public final class CalendarWeekStore: ObservableObject {
    /// Overlaid calendars are read-only: every refused write surfaces this.
    public static let readOnlyOverlayMessage = "Other calendars are read-only"
    /// Sync week fetch (runs off-main). Throws `CoreCallError` on failure.
    public typealias WeekFetcher = @Sendable (Int64) throws -> CalWeekResponse
    /// `(subject, start, end, timeZone, online, idempotencyKey)`: one key
    /// per user submission, stable across the create and any post-only
    /// retry, so a re-tap or transport retry never creates a second event.
    public typealias ScheduleRunner = @Sendable (
        String, String, String, String, Bool, String
    ) throws -> CalEventResult
    public typealias CancelRunner = @Sendable (String) throws -> CalCancelResult
    /// `(team id, channel id, subject, start, end, join URL?)` → channel post.
    public typealias AnnounceRunner = @Sendable (
        String, String, String, Date, Date, String?
    ) throws -> Void

    /// Latest meetings (only meaningful in `.loaded`; stale otherwise).
    @Published public internal(set) var meetings: [MeetingItem] = []
    /// Current content state. Starts `.loading`.
    @Published public internal(set) var state: MeetingsState = .loading
    /// Week midnight the grid covers (Monday when Monday-first).
    @Published public internal(set) var weekStart: Date
    /// Selected grid day (`"yyyy-MM-dd"`); nil = today when in week.
    @Published public var selectedDayKey: String?
    /// Schedule sheet visibility.
    @Published public var showSchedule = false
    /// Schedule POST in flight.
    @Published public private(set) var scheduling = false
    /// Last schedule failure (user-facing). Nil when clear.
    @Published public private(set) var scheduleError: String?
    /// Idempotency key of the open schedule submission (nil when idle):
    /// one key per user tap, stable across the create and any post-only
    /// retry, fresh on every new submission.
    @Published public private(set) var scheduleIdempotencyKey: String?
    /// Explicit partial success: the event was created but the channel
    /// post failed. The event stays in the grid; `retryPendingPost()`
    /// retries only the post (re-tapping Schedule routes there too, so a
    /// retry can never create a second event). Nil when there is none.
    @Published public private(set) var pendingPost: PendingChannelPost?
    /// Event id with a cancel in flight (nil when idle).
    @Published public private(set) var cancelingID: String?
    /// Last cancel failure (user-facing). Nil when clear.
    @Published public private(set) var cancelError: String?
    /// A paged-to week is fetching behind the week on screen (header
    /// and rows stay the old week's until it lands).
    @Published public private(set) var isLoadingWeek = false
    /// Day the Day view shows and the date navigation counts from.
    @Published public internal(set) var focusDay: Date
    /// First of the month the Month view shows (after its weeks land).
    @Published public internal(set) var monthStart: Date
    /// First grid day of that month (week start on or before the 1st).
    @Published public internal(set) var monthGridStart: Date
    /// Grid rows (weeks) of the month shown.
    @Published public internal(set) var monthWeeks = 5
    /// Rows of every week in the month grid (deduplicated).
    @Published public internal(set) var monthMeetings: [MeetingItem] = []
    /// A month's weeks are fetching behind the month on screen.
    @Published public internal(set) var isLoadingMonth = false
    /// The month grid has data (false until the first month lands).
    /// Only a fully loaded month sets this: a partial grid never paints
    /// as complete (missing weeks stay missing, never empty).
    @Published public internal(set) var monthLoaded = false
    /// First of the month the UI asked for. While its weeks load, the
    /// last complete month stays on screen; on failure the failed weeks
    /// are explicit (`monthMissingWeeks`, `monthError` + Retry).
    @Published public internal(set) var requestedMonthStart: Date?
    /// Requested-month week starts with no usable data (explicit partial).
    @Published public internal(set) var monthMissingWeeks: [Date] = []
    /// Last month-grid failure (user-facing). Nil when clear.
    @Published public internal(set) var monthError: String?
    /// Details read per event id (body, attachments, fresh responses).
    @Published public internal(set) var details: [String: CalendarEventDetail] = [:]
    @Published public internal(set) var detailLoading: Set<String> = []
    @Published public internal(set) var detailErrors: [String: String] = [:]
    /// Event id with an RSVP in flight.
    @Published public internal(set) var respondingID: String?
    /// Last RSVP failure (user-facing).
    @Published public internal(set) var rsvpError: String?
    /// An edit PATCH is in flight / its last failure.
    @Published public internal(set) var updating = false
    @Published public internal(set) var updateError: String?
    /// Lobby + presenter choice per event id (middle tier, organizer
    /// online meetings only); ids loading; last failure; id saving.
    @Published public internal(set) var optionsSelections: [String: MeetingOptionsReader.Selection] = [:]
    @Published public internal(set) var optionsLoading: Set<String> = []
    @Published public internal(set) var optionsError: String?
    @Published public internal(set) var savingOptionsID: String?
    /// Overlaid-calendar rows for the shown month (read-only).
    @Published public internal(set) var overlayMonthMeetings: [String: [MeetingItem]] = [:]
    /// Meet now create in flight / its last failure.
    @Published public internal(set) var meetingNow = false
    @Published public internal(set) var meetNowError: String?
    /// Forward in flight / its last failure (CALDETAIL).
    @Published public internal(set) var forwarding = false
    @Published public internal(set) var forwardError: String?
    /// Personal-field edit (show as / reminder / categories / private)
    /// failure; the row rolls back.
    @Published public internal(set) var personalError: String?
    /// Outlook categories offered by Categorize (master list, else
    /// Outlook's defaults + names already in use).
    @Published public internal(set) var categoryList: [CalendarCategory] = []
    /// Attachment id → where it was saved; downloads in flight; failures.
    @Published public internal(set) var savedAttachments: [String: URL] = [:]
    @Published public internal(set) var downloading: Set<String> = []
    @Published public internal(set) var attachmentErrors: [String: String] = [:]
    /// Scheduling assistant: free/busy per address for the window read.
    @Published public internal(set) var freeBusy: [CalendarFreeBusy] = []
    /// The exact request the visible `freeBusy` rows (or the in-flight
    /// read) belong to: normalized addresses + window. The assistant
    /// binds every suggestion, band label and write to this — rows from
    /// an old day or recipient set are stale, never advice.
    @Published public internal(set) var freeBusyEmails: [String] = []
    @Published public internal(set) var freeBusyFrom: Date?
    @Published public internal(set) var freeBusyTo: Date?
    @Published public internal(set) var freeBusyLoading = false
    @Published public internal(set) var freeBusyError: String?

    /// Whether the loaded (or loading) free/busy read is exactly the
    /// `emails` + `[from, to)` request: same normalized set, same
    /// instants. Anything else on screen is a previous request's rows.
    public func freeBusyCovers(_ emails: [String], from: Date, to: Date) -> Bool {
        Set(freeBusyEmails) == Set(emails.map { $0.lowercased() })
            && freeBusyFrom == from && freeBusyTo == to
    }
    /// Last removal ("Delete" on an invitation) failure.
    @Published public internal(set) var removeError: String?
    /// Duplicate / webinar create in flight and its last failure.
    /// Occurrences per series master id (View series / Show all instances).
    @Published public internal(set) var seriesInstances: [String: [MeetingItem]] = [:]
    @Published public internal(set) var instancesLoading: Set<String> = []
    @Published public internal(set) var instancesError: [String: String] = [:]
    @Published public internal(set) var creating = false
    @Published public internal(set) var createError: String?
    /// Webinar configure in flight and its last failure.
    @Published public internal(set) var webinarSaving = false
    @Published public internal(set) var webinarSaveError: String?
    /// Registrants per webinar id; ids in flight; failures per id.
    @Published public internal(set) var webinarRegs: [String: [WebinarRegistrant]] = [:]
    @Published public internal(set) var webinarRegsLoading: Set<String> = []
    @Published public internal(set) var webinarRegsError: [String: String] = [:]
    /// Multi-calendar overlay (read-only): the mailbox's extra
    /// calendars, the overlaid ids, and their rows per calendar id.
    @Published public internal(set) var overlayCalendars: [CalendarFeed] = []
    @Published public var overlayIDs: Set<String> = []
    @Published public internal(set) var overlayMeetings: [String: [MeetingItem]] = [:]
    /// Per-operation overlay state (C9): the calendars list, week-grid
    /// and month-grid reads each own their loading flag and last error,
    /// so one completion can never clear or set another's indicator.
    @Published public internal(set) var calendarsLoading = false
    @Published public internal(set) var overlayWeekLoading = false
    @Published public internal(set) var overlayMonthLoading = false
    @Published public internal(set) var calendarsError: String?
    @Published public internal(set) var overlayWeekError: String?
    @Published public internal(set) var overlayMonthError: String?
    /// Union of the per-operation states (single UI label reads this).
    public var overlayLoading: Bool { calendarsLoading || overlayWeekLoading || overlayMonthLoading }
    public var overlayError: String? { overlayWeekError ?? overlayMonthError ?? calendarsError }
    /// Account whose mailbox is on screen (host-set; nil = unknown). A
    /// change ends the old mailbox's session: every in-flight read is
    /// invalidated (C9 + the per-operation account captures), and every
    /// account-owned row is dropped so the new account never paints —
    /// or persists — the old one's weeks, details, attachments,
    /// options, registrants, instances, categories, or free/busy grid.
    /// The host refreshes behind.
    public var accountID: String? {
        didSet {
            if accountID != oldValue {
                calendarsGeneration &+= 1
                overlayWeekGeneration &+= 1
                overlayMonthGeneration &+= 1
                freeBusyGeneration &+= 1
                // Invalidate the week/month pipelines too: `fetch` and
                // `showMonth` drop stale completions on these.
                loadGeneration &+= 1
                monthGeneration &+= 1
                // Dropped completions return before touching state, so
                // reset the in-flight indicators + stale errors here.
                calendarsLoading = false
                overlayWeekLoading = false
                overlayMonthLoading = false
                freeBusyLoading = false
                isLoadingWeek = false
                isLoadingMonth = false
                calendarsError = nil
                overlayWeekError = nil
                overlayMonthError = nil
                freeBusyError = nil
                scheduleError = nil
                scheduleIdempotencyKey = nil
                pendingPost = nil
                cancelError = nil
                rsvpError = nil
                updateError = nil
                personalError = nil
                forwardError = nil
                removeError = nil
                meetNowError = nil
                createError = nil
                webinarSaveError = nil
                optionsError = nil
                // Account-owned rows: weeks, month grid, details,
                // attachments, options, registrants, instances,
                // categories, free/busy, overlays. The grids repaint
                // from the host's refresh (no stale rows meanwhile).
                meetings = []
                state = .loading
                monthMeetings = []
                monthLoaded = false
                requestedMonthStart = nil
                monthMissingWeeks = []
                monthError = nil
                weekCache = [:]
                prefetching.removeAll()
                pendingWeekStart = nil
                details = [:]
                detailLoading.removeAll()
                detailErrors = [:]
                optionsSelections = [:]
                optionsLoading.removeAll()
                savingOptionsID = nil
                overlayCalendars = []
                overlayMeetings = [:]
                overlayMonthMeetings = [:]
                freeBusy = []
                freeBusyEmails = []
                freeBusyFrom = nil
                freeBusyTo = nil
                categoryList = []
                categoriesLoaded = false
                savedAttachments = [:]
                attachmentErrors = [:]
                downloading.removeAll()
                forwarding = false
                scheduling = false
                cancelingID = nil
                respondingID = nil
                updating = false
                meetingNow = false
                creating = false
                webinarSaving = false
                webinarRegs = [:]
                webinarRegsLoading.removeAll()
                webinarRegsError = [:]
                seriesInstances = [:]
                instancesLoading.removeAll()
                instancesError = [:]
                lastAnnouncedChannel = nil
            }
        }
    }
    /// The channel a new meeting was last posted to (sheet confirmation).
    @Published public internal(set) var lastAnnouncedChannel: ChannelTarget?

    /// Seven `"yyyy-MM-dd"` keys for the grid header row.
    public var dayKeys: [String] {
        CalWeek.dayKeys(weekStart: weekStart, calendar: calendar)
    }

    /// Meetings bucketed into the 7 grid columns.
    public var columns: [[MeetingItem]] {
        CalWeek.bucket(meetings, weekStart: weekStart, calendar: calendar)
    }

    /// Rows for the selected day (today when in week and nothing picked).
    public var selectedMeetings: [MeetingItem] {
        let keys = dayKeys
        let key: String?
        if let picked = selectedDayKey, keys.contains(picked) {
            key = picked
        } else {
            let today = dayKeyFormatter.string(from: Date())
            key = keys.contains(today) ? today : keys.first
        }
        guard let key else { return [] }
        return meetings
            .filter { CalWeek.occurs($0, on: key) }
            .sorted { ($0.start ?? "~") < ($1.start ?? "~") }
    }

    let weekFetcher: WeekFetcher
    private let scheduleRunner: ScheduleRunner
    private let cancelRunner: CancelRunner
    private let announceRunner: AnnounceRunner
    /// Detail / RSVP / edit / Meet now calls (live: Graph).
    let runners: CalendarRunners
    /// Display calendar; its zone follows the system time zone.
    public internal(set) var calendar: Calendar
    let localEdits: Bool
    /// Demo launch only: demo details and Meet now rows.
    let demoGate: DemoGate?
    var dayKeyFormatter: DateFormatter
    var timeZoneObserver: AnyCancellable?
    /// Fetch the weeks either side of the one shown after it lands.
    let prefetchesAdjacentWeeks: Bool
    /// Bumped per month show (stale-drop for fast month paging).
    var monthGeneration: UInt64 = 0
    /// Per-operation request identity (C9): bumped by every calendars /
    /// week-overlay / month-overlay / free-busy fetch. A completion
    /// applies only while its generation is still the newest, so an
    /// older call can never publish over (or clear) a newer one.
    var calendarsGeneration: UInt64 = 0
    var overlayWeekGeneration: UInt64 = 0
    var overlayMonthGeneration: UInt64 = 0
    var freeBusyGeneration: UInt64 = 0
    /// B10 per-event write generation: concurrent personal-field writes
    /// to the same event apply only the newest op's server read-back; a
    /// stale success is dropped (its write already landed server-side).
    var personalGen: [String: UInt64] = [:]
    /// Categories fetch in flight (C9: blocks refetch storms while the
    /// first read runs; `categoriesLoaded` sets only on success).
    var categoriesLoading = false
    /// Demo Meet now ids.
    var meetNowCount = 0
    /// Categories read once per session.
    var categoriesLoaded = false
    /// Folder attachment downloads land in (tests: a temp dir).
    public var downloadsFolder: () -> URL = { UserFolders.downloads() }
    /// Weeks fetched this session by week start, with fetch time.
    var weekCache: [Int64: (response: CalWeekResponse, at: Date)] = [:]
    var prefetching: Set<Int64> = []
    /// Target week while its fetch runs behind the week on screen;
    /// further ‹ › presses count from it.
    var pendingWeekStart: Date?
    /// A cached week younger than this shows without a refetch.
    public static let weekFreshness: TimeInterval = 300

    public init(
        weekStart: Date = CalWeek.startOfWeek(containing: Date()),
        calendar: Calendar = .current,
        weekFetcher: @escaping WeekFetcher = { try CalendarGraph.production().week(start: $0) },
        scheduleRunner: @escaping ScheduleRunner = CalendarRunners.graphSchedule,
        cancelRunner: @escaping CancelRunner = CalendarRunners.graphCancel,
        announceRunner: @escaping AnnounceRunner = {
            try CalendarGraph.production().announceChannelMeeting(
                teamID: $0, channelID: $1, subject: $2, start: $3, end: $4, joinURL: $5)
        },
        runners: CalendarRunners = .production,
        localEdits: Bool = false,
        demoGate: DemoGate? = nil,
        prefetchAdjacentWeeks: Bool = false
    ) {
        self.prefetchesAdjacentWeeks = prefetchAdjacentWeeks
        self.weekStart = calendar.startOfDay(for: weekStart)
        self.calendar = calendar
        self.weekFetcher = weekFetcher
        self.scheduleRunner = scheduleRunner
        self.cancelRunner = cancelRunner
        self.announceRunner = announceRunner
        self.runners = runners
        self.localEdits = localEdits
        self.demoGate = demoGate
        self.focusDay = calendar.startOfDay(for: Date())
        self.monthStart = calendar.startOfDay(for: weekStart)
        self.monthGridStart = calendar.startOfDay(for: weekStart)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.calendar = calendar
        fmt.timeZone = calendar.timeZone
        fmt.dateFormat = "yyyy-MM-dd"
        self.dayKeyFormatter = fmt
        observeTimeZone()
    }

    /// Bumped by every `load()`; a finishing load applies only while it
    /// is still the newest one (stale-drop for fast week paging).
    var loadGeneration: UInt64 = 0

    /// NOLOAD: last-good snapshot store (nil = memory only / demo).
    public var snapshots: SectionCache?
    static let snapshotKey = "calendar"
    /// Weeks kept on disk: this week ± this many.
    static let snapshotSpanWeeks: Int64 = 4

    struct CachedWeek: Codable {
        let response: CalWeekResponse
        let at: Date
    }

    /// Paint the last good weeks before any fetch: the shown week lands
    /// at once (stale weeks still revalidate behind — `weekFreshness`).
    @discardableResult
    public func restoreSnapshot() -> Bool {
        guard let snap = snapshots?.load([String: CachedWeek].self, key: Self.snapshotKey)
        else { return false }
        for (k, w) in snap {
            guard let start = Int64(k), weekCache[start] == nil else { continue }
            weekCache[start] = (w.response, w.at)
        }
        guard meetings.isEmpty, let hit = weekCache[key(weekStart)] else { return false }
        meetings = hit.response.meetings
        state = hit.response.meetings.isEmpty ? .empty : .loaded
        return true
    }

    func saveSnapshot() {
        guard let snapshots else { return }
        let now = key(CalWeek.startOfWeek(containing: Date()))
        let span = Self.snapshotSpanWeeks * 7 * 86_400
        var out: [String: CachedWeek] = [:]
        for (k, w) in weekCache where abs(k - now) <= span + 86_400 {
            out[String(k)] = CachedWeek(response: w.response, at: w.at)
        }
        snapshots.save(out, key: Self.snapshotKey)
    }

    /// Prefetch one week into the cache (launch / idle pass; no UI
    /// change). Weeks already fresh are skipped. A completion that
    /// lands after an account switch is dropped, never cached under
    /// the new account.
    public func prefetchWeek(offset: Int) async {
        guard let s = calendar.date(byAdding: .day, value: 7 * offset, to: weekStart) else { return }
        let k = key(s)
        if let hit = weekCache[k], Date().timeIntervalSince(hit.at) < Self.weekFreshness { return }
        guard prefetching.insert(k).inserted else { return }
        let fetcher = weekFetcher
        let account = accountID
        let resp = try? await Task.blocking(priority: .utility) { try fetcher(k) }.value
        prefetching.remove(k)
        guard account == accountID else { return }
        if let resp {
            weekCache[k] = (resp, Date())
            saveSnapshot()
            if k == key(weekStart), !isLoadingWeek, state != .loading {
                meetings = resp.meetings
                state = resp.meetings.isEmpty ? .empty : .loaded
            }
        }
    }

    /// Fetch the current week window. A slower earlier load that finishes
    /// after a newer one started (or after the week moved) is dropped, so
    /// it can never overwrite the newer week's meetings or state.
    public func load() async {
        pendingWeekStart = nil
        await fetch(weekStart, behind: false)
    }

    func key(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970) }

    /// Fetch `target`. `behind`: the week on screen (header + rows) stays
    /// until the target lands; otherwise the pane shows `.loading`.
    func fetch(_ target: Date, behind: Bool) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        let account = accountID
        if behind { isLoadingWeek = true } else { state = .loading }
        let fetcher = weekFetcher
        let start = key(target)
        let result: Result<CalWeekResponse, Error>
        do {
            result = .success(try await Task.blocking { try fetcher(start) }.value)
        } catch {
            result = .failure(error)
        }
        guard Self.isCurrent(
            generation: generation, latest: loadGeneration,
            start: start, weekStart: key(pendingWeekStart ?? weekStart)),
            account == accountID
        else { return }
        if case .success(let response) = result {
            weekCache[start] = (response, Date())
            saveSnapshot()
        }
        pendingWeekStart = nil
        isLoadingWeek = false
        switch result {
        case .success(let response):
            weekStart = target
            meetings = response.meetings
            state = response.meetings.isEmpty ? .empty : .loaded
            prefetch(around: target)
            refreshOverlay()
        case .failure(let error):
            state = .error(Self.message(for: error))
        }
    }

    /// Show `target`: cached → at once (refetched behind when stale);
    /// nothing on screen yet → plain load; else fetched behind the week
    /// on screen.
    func go(to target: Date) {
        if let hit = weekCache[key(target)] {
            loadGeneration &+= 1 // an in-flight fetch for another week no longer applies
            pendingWeekStart = nil
            isLoadingWeek = false
            weekStart = target
            meetings = hit.response.meetings
            state = hit.response.meetings.isEmpty ? .empty : .loaded
            prefetch(around: target)
            refreshOverlay()
            if Date().timeIntervalSince(hit.at) > Self.weekFreshness {
                pendingWeekStart = target
                Task { await fetch(target, behind: true) }
            }
            return
        }
        if state == .loading && meetings.isEmpty {
            weekStart = target
            Task { await load() }
        } else {
            pendingWeekStart = target
            Task { await fetch(target, behind: true) }
        }
    }

    /// Fetch the weeks before and after `start` into the cache (quietly;
    /// a failure just leaves the week uncached). A completion that lands
    /// after an account switch is dropped, never cached under the new
    /// account.
    private func prefetch(around start: Date) {
        guard prefetchesAdjacentWeeks else { return }
        let account = accountID
        for days in [-7, 7] {
            guard let s = calendar.date(byAdding: .day, value: days, to: start) else { continue }
            let k = key(s)
            guard weekCache[k] == nil, prefetching.insert(k).inserted else { continue }
            let fetcher = weekFetcher
            Task {
                let resp = try? await Task.blocking { try fetcher(k) }.value
                prefetching.remove(k)
                guard account == accountID else { return }
                if let resp, weekCache[k] == nil {
                    weekCache[k] = (resp, Date())
                    saveSnapshot()
                }
            }
        }
    }

    /// Pure stale-drop rule: a load result applies only when it is the
    /// newest load and was fetched for the week currently shown.
    nonisolated static func isCurrent(
        generation: UInt64, latest: UInt64, start: Int64, weekStart: Int64
    ) -> Bool {
        generation == latest && start == weekStart
    }

    /// Fire-and-forget reload (error-state Retry, week paging).
    public func refresh() {
        Task { await load() }
    }

    /// Shift the window one week back and reload.
    public func prevWeek() {
        shiftWeek(by: -7)
    }

    /// Shift the window one week forward and reload.
    public func nextWeek() {
        shiftWeek(by: 7)
    }

    /// Jump to the week containing `date` (Today) and reload; no-op when
    /// that week is already shown.
    public func showWeek(containing date: Date) {
        let start = calendar.startOfDay(for: CalWeek.startOfWeek(containing: date, calendar: calendar))
        guard start != (pendingWeekStart ?? weekStart) else { return }
        go(to: start)
    }

    private func shiftWeek(by days: Int) {
        let from = pendingWeekStart ?? weekStart
        guard let target = calendar.date(byAdding: .day, value: days, to: from) else { return }
        go(to: target)
    }

    /// Schedule one meeting (`start`/`end` are Graph datetimes). Empty
    /// subjects and inverted ranges fail locally; on success the created
    /// event lands through the one upsert path over its actual range
    /// (`insert`) and the sheet closes. `channel`: also announce the
    /// meeting in that channel (the event itself is created on the
    /// organizer calendar; the post is the channel leg). A re-tap while
    /// the create runs is dropped; a re-tap after a partial success
    /// retries only the channel post, never a second create.
    public func schedule(subject: String, start: String, end: String, online: Bool,
                         channel: ChannelTarget? = nil) {
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            scheduleError = "Subject is required"
            return
        }
        guard end > start else {
            scheduleError = "End must be after start"
            return
        }
        // A pending post means a same-shaped event already exists:
        // retry only the post, never a second create. A different
        // submission abandons the stale retry and proceeds (its failure
        // is replaced below).
        if let pending = pendingPost {
            let same = pending.event.subject == trimmed
                && pending.event.start?.prefix(19) == start.prefix(19)
                && pending.event.end?.prefix(19) == end.prefix(19)
                && pending.channel == channel
            if same {
                retryPendingPost()
                return
            }
            pendingPost = nil
        }
        guard !scheduling else { return }
        if localEdits {
            insert(MeetingItem(
                meetingId: "demo-cal-local-\(meetings.count + 1)",
                subject: trimmed, start: start, end: end,
                isOrganizer: true, isOnline: online))
            lastAnnouncedChannel = channel
            scheduleError = nil
            showSchedule = false
            return
        }
        let runner = scheduleRunner
        let announcer = announceRunner
        let timeZone = TimeZone.current.identifier
        let idempotencyKey = UUID().uuidString
        scheduleError = nil
        pendingPost = nil
        lastAnnouncedChannel = nil
        scheduleIdempotencyKey = idempotencyKey
        scheduling = true
        let account = accountID
        Task.blocking { [weak self] in
            do {
                let created = try runner(trimmed, start, end, timeZone, online, idempotencyKey)
                let postError: String? = {
                    guard let channel else { return nil }
                    do {
                        try Self.post(created.event, to: channel, zone: timeZone, announcer: announcer)
                        return nil
                    } catch {
                        return Self.partialPostMessage(for: error)
                    }
                }()
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    // A creation that lands after an account switch
                    // belongs to the old mailbox: never plant its row
                    // here, only release the sheet state.
                    self.scheduling = false
                    self.showSchedule = false
                    guard account == self.accountID else { return }
                    if !self.insert(created.event) {
                        // Unplaceable date (never happens for validated
                        // input): keep the old visible-append so a
                        // created event is never silently lost.
                        self.meetings.append(created.event)
                        if self.state == .empty { self.state = .loaded }
                    }
                    if let channel, let postError {
                        // Explicit partial success: the event is created
                        // and shown; only the post is still outstanding.
                        self.pendingPost = PendingChannelPost(
                            event: created.event, channel: channel, timeZone: timeZone)
                        self.lastAnnouncedChannel = nil
                        self.scheduleError = postError
                    } else {
                        self.pendingPost = nil
                        self.scheduleIdempotencyKey = nil
                        self.lastAnnouncedChannel = channel
                        self.scheduleError = nil
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.scheduling = false
                    self.scheduleIdempotencyKey = nil
                    guard account == self.accountID else { return }
                    self.scheduleError = Self.message(for: error)
                }
            }
        }
    }

    /// Retry only the outstanding channel post (the event already exists:
    /// the create runner is never called again). No-op without a pending
    /// post or while a post runs.
    public func retryPendingPost() {
        guard let pending = pendingPost, !scheduling else { return }
        let announcer = announceRunner
        scheduling = true
        let account = accountID
        Task.blocking { [weak self] in
            let postError: String?
            do {
                try Self.post(pending.event, to: pending.channel,
                              zone: pending.timeZone, announcer: announcer)
                postError = nil
            } catch {
                postError = Self.partialPostMessage(for: error)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.scheduling = false
                guard account == self.accountID else { return }
                if let postError {
                    self.scheduleError = postError
                } else {
                    self.pendingPost = nil
                    self.scheduleIdempotencyKey = nil
                    self.lastAnnouncedChannel = pending.channel
                    self.scheduleError = nil
                }
            }
        }
    }

    /// One channel-post attempt for an already-created event.
    private nonisolated static func post(
        _ event: MeetingItem, to channel: ChannelTarget, zone: String,
        announcer: AnnounceRunner
    ) throws {
        guard let s = CalendarTime.instant(event.start ?? "", zone: zone),
              let e = CalendarTime.instant(event.end ?? "", zone: zone) else {
            throw CoreCallError.failed("calendar: bad meeting time")
        }
        try announcer(channel.teamID, channel.channelID, event.subject, s, e,
                      event.joinURL)
    }

    /// The explicit partial-success copy (kept exact: tests pin it).
    private nonisolated static func partialPostMessage(for error: Error) -> String {
        "Scheduled, but the channel post failed: \(message(for: error))"
    }

    /// Dismiss the schedule sheet and clear its error and any pending
    /// post (the created event stays in the grid; leaving the flow drops
    /// the post-only retry).
    public func dismissSchedule() {
        showSchedule = false
        scheduleError = nil
        pendingPost = nil
        if !scheduling { scheduleIdempotencyKey = nil }
    }

    /// Cancel one meeting. On success every copy of the affected
    /// occurrence (or the master plus its occurrences) drops — the week
    /// grid, the month grid, every cached week, the detail rows and the
    /// series lists — through the one removal path; on failure the rows
    /// stay and `cancelError` surfaces. No-op while a cancel runs.
    /// Overlaid-calendar rows are read-only: cancelling is refused.
    public func cancel(eventID: String) {
        guard cancelingID == nil else { return }
        if overlayCalendarID(for: eventID) != nil {
            cancelError = Self.readOnlyOverlayMessage
            return
        }
        // A master cancel drops its occurrences too; an occurrence
        // cancel leaves the master and its siblings alone.
        let match: (MeetingItem) -> Bool = {
            $0.id == eventID || $0.info?.seriesMasterID == eventID
        }
        if localEdits {
            mutateRows(match, { _ in nil })
            cancelError = nil
            return
        }
        let runner = cancelRunner
        cancelError = nil
        cancelingID = eventID
        // B10 initiation binding: a switch mid-flight still clears the
        // in-flight marker, but never mutates B's rows or error state.
        let account = accountID
        Task.blocking { [weak self] in
            do {
                _ = try runner(eventID)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.cancelingID = nil
                    // A cancel that lands after an account switch must
                    // not mutate the new account's grid.
                    guard account == self.accountID else { return }
                    self.mutateRows(match, { _ in nil })
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.cancelingID = nil
                    guard account == self.accountID else { return }
                    self.cancelError = Self.message(for: error)
                }
            }
        }
    }

    nonisolated static func message(for error: Error) -> String {
        FriendlyError.message(for: error)
    }
}

/// Calendar labels (fid-lists D25): exact Teams copy, pinned by
/// FidListsTests. Moved from CalendarWeekView.swift (scratch-ui
/// rebuild deleted the view; the label contract stays).
public enum CalendarLabels {
    /// Calendar button + sheet title: Teams "New meeting".
    public static let newMeeting = "New meeting"
}
