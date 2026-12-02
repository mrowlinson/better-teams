// ReadCore.swift — R14 om-later-b4: B4 reads moved from Rust FFI to
// Swift (Graph/URLSession). Exact port of the ostmac-core backing fns +
// ost::api projections; same envelopes, same error codes, same query
// shapes. Blocking network: call off the main thread (same contract as
// the old blocking FFI).
import Foundation

// MARK: - Sync GET seam (tests inject stubs; zero live network)

/// One sync GET result.
struct ReadHTTPResponse: Sendable {
    let status: Int
    let data: Data
}

protocol ReadFetcher: Sendable {
    func get(url: URL, headers: [String: String]) throws -> ReadHTTPResponse
}

/// URLSession-backed sync GET (semaphore bridge; production use).
/// One intentionally reused ephemeral session (never .shared): no ambient
/// cookies or credential storage, and the delegate revalidates every
/// redirect before a credential is forwarded (S1 + P2-B02). A fresh
/// delegate-backed session per read leaked sockets without bound.
struct URLSessionReadFetcher: ReadFetcher {
    private static let sharedSession = URLSession(
        configuration: CredentialedSession.configuration(),
        delegate: CredentialedRedirectDelegate(
            services: [.graph, .csa, .chat]),
        delegateQueue: nil)

    private let session: URLSession

    init(session: URLSession? = nil) {
        self.session = session ?? Self.sharedSession
    }

    func get(url: URL, headers: [String: String]) throws -> ReadHTTPResponse {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let request = req  // immutable copy for the concurrent closure
        let session = self.session
        return try SyncBridge.run {
            let (data, resp) = try await session.data(for: request)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return ReadHTTPResponse(status: status, data: data)
        }
    }
}

/// Sync-over-async bridge (callers already run off-main; same blocking
/// contract the FFI `block_on` had).
///
/// The bridged op runs on `executor` (its own GCD queue), never the
/// Swift cooperative pool. Callers block their thread in `sem.wait`, and
/// most callers are `Task.detached` bodies on that same pool: when every
/// pool thread was such a waiter, the ops they waited on could not start
/// or resume, and every Swift read in the app (chat list, conversation
/// open) stalled until some blocking call elsewhere returned.
///
/// The wait is bounded (`timeout`, default 120 s): a wedged op fails
/// the caller instead of parking its thread forever. This bounds the
/// caller's wait, not the work — cancel the work (or bound it with a
/// transport deadline) separately.
enum SyncBridge {
    private final class Box<T>: @unchecked Sendable {
        var value: Result<T, Error>?
    }

    /// A wait deadline that expired while the bridged op still held the
    /// caller's thread. Distinct from an op failure: the op keeps
    /// running; only the wait ended.
    public struct SyncBridgeTimeout: Error, Sendable, Equatable {
        public let timeout: TimeInterval
        public init(timeout: TimeInterval) {
            self.timeout = timeout
        }
    }

    /// Task executor on a concurrent GCD queue (threads outside the pool).
    final class QueueExecutor: TaskExecutor, @unchecked Sendable {
        private let queue = DispatchQueue(
            label: "dev.ostmac.syncbridge", qos: .userInitiated, attributes: .concurrent)

        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            let executor = asUnownedTaskExecutor()
            queue.async { job.runSynchronously(on: executor) }
        }
    }

    static let executor = QueueExecutor()

    /// Bounded wait (default 120 s): a wedged op throws
    /// `SyncBridgeTimeout` instead of parking the caller's thread
    /// forever. The op itself keeps running to completion (its result
    /// is dropped); pair this with the underlying transport deadline
    /// (URLSession request timeout) for the actual work bound.
    static func run<T: Sendable>(
        _ op: @Sendable @escaping () async throws -> T,
        timeout: TimeInterval = 120
    ) throws -> T {
        let box = Box<T>()
        let sem = DispatchSemaphore(value: 0)
        Task(executorPreference: executor) {
            do {
                box.value = .success(try await op())
            } catch {
                box.value = .failure(error)
            }
            sem.signal()
        }
        guard sem.wait(timeout: .now() + timeout) == .success else {
            throw SyncBridgeTimeout(timeout: timeout)
        }
        return try box.value!.get()
    }
}

/// Injected seams for one read call.
struct ReadContext {
    var store: any TokenStore
    var http: any ReadFetcher
    var refresher: any TokenRefreshFetcher
    var now: @Sendable () -> UInt64
    /// The owner's meeting-chat notification settings (CHATSYNC3 R1);
    /// production shares one, a test context gets its own.
    var meetingChatSettings = MeetingChatSettingsCache()
}

// MARK: - CoreReads (moved B4 symbols)

/// Swift-native implementations of the moved B4 reads. Same response
/// models as the old FFI; failures throw `CoreCallError.failed` with the
/// same `code: detail` message the envelope decode produced.
public enum CoreReads {
    static let graphBase = "https://graph.microsoft.com/v1.0"

    // MARK: public entry points (production seams)

    public static func whoami() throws -> WhoamiResponse {
        try whoami(profile: CoreLocal.activeProfileID(), ctx: production())
    }

    public static func whoami(profile: String) throws -> WhoamiResponse {
        try whoami(profile: profile, ctx: production())
    }

    /// Own presence from the Teams presence service (GRAPHSWEEP; Graph
    /// `/me/presence` needs Presence.Read, which the Teams token lacks).
    public static func presence() throws -> PresenceResponse {
        try SyncBridge.run { try await UnifiedPresence.own() }
    }

    public static func teams() throws -> TeamsResponse {
        try teams(profile: CoreLocal.activeProfileID())
    }

    /// Joined teams for one explicit profile (hosted-app reads pass
    /// the window's account; never ambient). Cache and coalescer keys
    /// include the profile so two accounts never share a slot.
    public static func teams(profile: String) throws -> TeamsResponse {
        let name = TomlConfig.normalize(profile)
        return try teams(profile: name, fetch: { try teams(profile: name, ctx: production()) })
    }

    /// P2-B05: profile-scoped coalescer slot + generation-guarded
    /// insert. `fetch` is the profile-bound read (production Graph, or
    /// an injected fake in tests). A `teamsCacheClear()` (sign-out,
    /// new sign-in, fresh token landing) that lands mid-fetch bumps
    /// the generation, so the late completion still returns to its
    /// own waiter but never repopulates the cache — a TTL is not an
    /// isolation boundary.
    static func teams(profile: String, fetch: () throws -> TeamsResponse) throws -> TeamsResponse {
        // Launch-r2: the launch fan-out (TeamsViewModel.load, planner
        // teams, TeamsSync kicks) fires teams() back-to-back — one
        // fetch, shared result, plus a short TTL for sequential
        // repeats. TTL (10s) stays under the TeamsSync tick (15s), so
        // every scheduled refresh still fetches fresh.
        let name = TomlConfig.normalize(profile)
        let gen = teamsCacheGenerationLocked()
        if let hit = freshTeamsCache(profile: name) { return hit }
        let resp = try teamsCoalescer.run(key: "teams:" + name, work: fetch)
        storeTeamsCacheIfCurrent(resp, profile: name, generation: gen)
        return resp
    }

    /// In-flight coalescer for the production teams fetch above.
    private static let teamsCoalescer = SyncCoalescer<TeamsResponse>()

    /// Launch-window cache for the production teams fetch above.
    nonisolated static let teamsCacheTTL: TimeInterval = 10
    private static let teamsCacheLock = NSLock()
    private static var teamsCache: [String: (at: Date, value: TeamsResponse)] = [:]

    private static func freshTeamsCache(profile: String) -> TeamsResponse? {
        teamsCacheLock.lock(); defer { teamsCacheLock.unlock() }
        guard let c = teamsCache[profile], Date().timeIntervalSince(c.at) < teamsCacheTTL else { return nil }
        return c.value
    }

    /// P2-B05: guarded insert — a late completion from before the
    /// latest invalidation must not repopulate the cache. Returns
    /// whether the value was stored.
    @discardableResult
    static func storeTeamsCacheIfCurrent(
        _ value: TeamsResponse, profile: String, generation: Int
    ) -> Bool {
        teamsCacheLock.lock(); defer { teamsCacheLock.unlock() }
        guard generation == teamsCacheGeneration else { return false }
        teamsCache[profile] = (Date(), value)
        return true
    }

    /// Invalidation generation (P2-B05): every `teamsCacheClear()`
    /// bumps it; `storeTeamsCacheIfCurrent` only writes when the
    /// fetch started under the current generation.
    private static var teamsCacheGeneration = 0

    private static func teamsCacheGenerationLocked() -> Int {
        teamsCacheLock.lock(); defer { teamsCacheLock.unlock() }
        return teamsCacheGeneration
    }

    /// Test seam: clear the production teams cache (test isolation).
    static func teamsCacheClear() {
        teamsCacheLock.lock(); defer { teamsCacheLock.unlock() }
        teamsCache = [:]
        teamsCacheGeneration += 1
    }

    public static func meetings(limit: Int32 = 20) throws -> MeetingsResponse {
        try meetings(limit: limit, ctx: production())
    }

    static func production() throws -> ReadContext {
        let store = try PersistentTokenStore(
            blob: KeychainTokenStore(), configDir: nil
        )
        return ReadContext(
            store: store, http: URLSessionReadFetcher(),
            refresher: URLSessionTokenFetcher.shared, now: { TokenStatus.nowSecs() },
            meetingChatSettings: .shared
        )
    }

    // MARK: whoami cache (mirrors Rust whoami_cache: per-profile slot)

    private static let cacheLock = NSLock()
    private static var cache: [String: WhoamiResponse] = [:]

    static func cached(profile: String) -> WhoamiResponse? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return cache[TomlConfig.normalize(profile)]
    }

    /// Test seam (mirrors Rust `whoami_cache_store`).
    static func whoamiCacheStore(profile: String, value: WhoamiResponse) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cache[TomlConfig.normalize(profile)] = value
    }

    /// Drop one profile's slot (sign-out / new sign-in there).
    public static func whoamiCacheClear(profile: String) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cache.removeValue(forKey: TomlConfig.normalize(profile))
    }

    /// Drop all slots (auth events whose profile is untracked here).
    public static func whoamiCacheClearAll() {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cache.removeAll()
    }

    // MARK: token plumbing (mirrors TeamsClient::new_for_profile)

    /// Fresh Graph Bearer [REDACTED] `code` on every failure (mirrors the
    /// Rust bail strings, including the login hint).
    static func graphToken(
        profile: String, code: String, ctx: ReadContext
    ) throws -> String {
        let slots = try ensureFresh(profile: profile, code: code, ctx: ctx)
        guard let g = slots.graphToken else {
            throw CoreCallError.failed(
                "\(code): No Graph token. Run 'teams-cli login' first."
            )
        }
        if g.isExpired(now: ctx.now()) {
            throw CoreCallError.failed(
                "\(code): Graph token expired. Run 'teams-cli login'."
            )
        }
        return g.token
    }

    /// Skype token for the native chat stack. Like Rust, skype expiry
    /// alone never triggers a refresh (only AAD/graph do) — an expired
    /// skype slot fails the read.
    static func skypeToken(
        profile: String, code: String, ctx: ReadContext
    ) throws -> (String, TokenSlots) {
        let slots = try ensureFresh(profile: profile, code: code, ctx: ctx)
        guard let s = slots.skypeToken else {
            throw CoreCallError.failed(
                "\(code): No Skype token. Run 'teams-cli login' first."
            )
        }
        if s.isExpired(now: ctx.now()) {
            throw CoreCallError.failed(
                "\(code): Skype token expired. Run 'teams-cli login'."
            )
        }
        return (s.token, slots)
    }

    /// Refresh-on-expiry (mirrors `TeamsClient::new_for_profile`) and
    /// return the reloaded slots.
    static func ensureFresh(
        profile: String, code: String, ctx: ReadContext
    ) throws -> TokenSlots {
        let name = TomlConfig.normalize(profile)
        var slots = ctx.store.load(profile: name)
        let now = ctx.now()
        let accessBad = slots.accessToken.map { $0.isExpired(now: now) } ?? true
        let graphBad = slots.graphToken.map { $0.isExpired(now: now) } ?? true
        if accessBad || graphBad {
            guard let rt = slots.refreshToken, !CredentialText.isBlank(rt) else {
                throw CoreCallError.failed(
                    "\(code): Token expired and no refresh token. Run 'teams-cli login'."
                )
            }
            let ok: Bool
            do {
                // Shared singleflight: overlapping reads for this profile
                // join one grant instead of racing rotations (msg-p2a
                // row 2 — `ensureFresh` no longer bypasses coordination).
                ok = try SyncBridge.run {
                    try await RefreshSingleflight.shared.refresh(
                        profile: name, store: ctx.store,
                        fetcher: ctx.refresher, now: ctx.now
                    )
                }
            } catch {
                throw CoreCallError.failed(
                    "\(code): Token refresh failed: \(error). Run 'teams-cli login'."
                )
            }
            guard ok else {
                throw CoreCallError.failed(
                    "\(code): No refresh token available. Run 'teams-cli login'."
                )
            }
            slots = ctx.store.load(profile: name)
        }
        return slots
    }

    // MARK: Graph GET (mirrors client::graph_get + check_response)

    static func graphGET(
        _ path: String, code: String, token: String, http: any ReadFetcher
    ) throws -> Data {
        // P2-B01: the final URL is gated for the Graph audience before the
        // Bearer attaches (backstop: the host is the graph constant, but no
        // send path may rely on string shape alone).
        guard let url = try? CredentialedOrigin.validated(
            graphBase + path, for: .graph)
        else {
            // The path can carry ids the caller interpolated: log the
            // redacted template, never the raw path.
            throw CoreCallError.failed("\(code): bad Graph path \(Log.pathTemplate(graphBase + path))")
        }
        let route = Log.pathTemplate(url.absoluteString)
        let resp: ReadHTTPResponse
        do {
            resp = try http.get(
                url: url, headers: ["Authorization": "Bearer \(token)"]
            )
        } catch {
            throw CoreCallError.failed("\(code): GET \(route) failed: \(Log.sanitizedError(String(describing: error)))")
        }
        if resp.status == 401 {
            throw CoreCallError.failed(
                "\(code): 401 Unauthorized for \(route). Token may be invalid -- run 'teams-cli login'."
            )
        }
        if !(200 ... 299).contains(resp.status) {
            let errCode = Log.errorCode(from: resp.data)
            throw CoreCallError.failed(
                errCode.isEmpty ? "\(code): HTTP \(resp.status) for \(route)"
                    : "\(code): HTTP \(resp.status) for \(route): \(errCode)"
            )
        }
        return resp.data
    }

    // MARK: whoami (GET /me, cached)

    private struct MePayload: Decodable {
        let id: String
        let displayName: String?
        let mail: String?
    }

    static func whoami(profile: String, ctx: ReadContext) throws -> WhoamiResponse {
        if let hit = cached(profile: profile) { return hit }
        let token = try graphToken(profile: profile, code: "whoami", ctx: ctx)
        let data = try graphGET("/me", code: "whoami", token: token, http: ctx.http)
        let me: MePayload
        do {
            me = try JSONDecoder().decode(MePayload.self, from: data)
        } catch {
            throw CoreCallError.failed("whoami: Failed to parse /me response: \(error)")
        }
        // Same envelope as the retired Rust `whoami_envelope`.
        var obj: [String: Any] = [
            "ok": true, "id": me.id,
            "display_name": me.displayName ?? "User",
        ]
        obj["mail"] = me.mail ?? NSNull()
        let out = try decodeOrThrow(
            WhoamiResponse.self,
            from: CoreLocal.statusJSONData(obj)
        )
        whoamiCacheStore(profile: profile, value: out)
        return out
    }

    // MARK: teams (GET /me/joinedTeams + per-team channels)

    private struct TeamsPayload: Decodable {
        struct Team: Decodable {
            let id: String
            let displayName: String?
        }
        let value: [Team]
    }

    private struct ChannelsPayload: Decodable {
        struct Channel: Decodable {
            let id: String
            let displayName: String?
            let description: String?
            let membershipType: String?
            let webUrl: String?
            let email: String?
            let isArchived: Bool?
        }
        let value: [Channel]
    }

    static func teams(ctx: ReadContext) throws -> TeamsResponse {
        try teams(profile: CoreLocal.activeProfileID(), ctx: ctx)
    }

    static func teams(profile: String, ctx: ReadContext) throws -> TeamsResponse {
        let token = try graphToken(
            profile: profile, code: "teams", ctx: ctx
        )
        let data = try graphGET(
            "/me/joinedTeams", code: "teams", token: token, http: ctx.http
        )
        let teams: TeamsPayload
        do {
            teams = try JSONDecoder().decode(TeamsPayload.self, from: data)
        } catch {
            throw CoreCallError.failed(
                "teams: Failed to parse joinedTeams response: \(error)"
            )
        }
        // TEAMSYNC: per-team channel GETs run concurrently (the tree
        // refresh was ~0.6 s per team sequentially); order is kept.
        let joined = teams.value
        var slots = [TeamItem?](repeating: nil, count: joined.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: joined.count) { i in
            let team = joined[i]
            // Channels failure degrades to an empty list (Rust parity).
            let channels = (try? graphGET(
                "/teams/\(team.id)/channels", code: "teams",
                token: token, http: ctx.http
            ))
                .flatMap { try? JSONDecoder().decode(ChannelsPayload.self, from: $0) }
                .map { payload in
                    payload.value.map { ch in
                        TeamChannel(
                            channelId: ch.id, name: ch.displayName ?? ch.id,
                            description: ch.description,
                            membershipType: ch.membershipType,
                            webUrl: ch.webUrl,
                            email: ch.email,
                            isArchived: ch.isArchived
                        )
                    }
                } ?? []
            let item = TeamItem(
                teamId: team.id, name: team.displayName ?? team.id,
                channels: channels
            )
            lock.lock(); slots[i] = item; lock.unlock()
        }
        let items = slots.compactMap { $0 }
        return TeamsResponse(ok: true, teams: items)
    }

    // MARK: meetings (GET calendarView, next 7 days)

    static func unixToISO8601(_ secs: UInt64) -> String {
        let days = Int64(secs / 86_400)
        let rem = secs % 86_400
        let (y, m, d) = civilFromDays(days + 719_468)
        func pad(_ v: UInt64, _ w: Int) -> String {
            let s = String(v)
            return String(repeating: "0", count: max(0, w - s.count)) + s
        }
        return "\(pad(UInt64(y), 4))-\(pad(UInt64(m), 2))-\(pad(UInt64(d), 2))" +
            "T\(pad(rem / 3600, 2)):\(pad((rem % 3600) / 60, 2)):\(pad(rem % 60, 2))Z"
    }

    /// Days since 0000-03-01 → (year, month, day). Hinnant's algorithm
    /// (verbatim port of the ost helper; inputs are non-negative).
    static func civilFromDays(_ z: Int64) -> (Int64, UInt32, UInt32) {
        let era = z / 146_097
        let doe = UInt64(z % 146_097)
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = Int64(yoe) + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = UInt32(doy - (153 * mp + 2) / 5 + 1)
        let m = UInt32(mp < 10 ? mp + 3 : mp - 9)
        return (m <= 2 ? y + 1 : y, m, d)
    }

    /// Percent-encode a query value (Graph datetimes carry `:`).
    static func encodeParam(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for b in s.utf8 {
            if (0x30 ... 0x39).contains(b) || (0x41 ... 0x5A).contains(b)
                || (0x61 ... 0x7A).contains(b)
                || b == 0x2D || b == 0x5F || b == 0x2E || b == 0x7E
            {
                out.append(Character(UnicodeScalar(b)))
            } else {
                out += String(format: "%%%02X", b)
            }
        }
        return out
    }

    /// Build the `calendarView` path for `[now, now+days]` (verbatim port).
    static func calendarViewPath(now: UInt64, days: UInt64, limit: Int) -> String {
        let start = unixToISO8601(now)
        let end = unixToISO8601(now + days * 86_400)
        return "/me/calendar/calendarView?startDateTime=\(encodeParam(start))" +
            "&endDateTime=\(encodeParam(end))&$top=\(limit)" +
            "&$orderby=start/dateTime" +
            "&$select=id,subject,isOnlineMeeting,onlineMeeting,start,end,organizer,webLink,isOrganizer"
    }

    private struct CalendarViewPayload: Decodable {
        struct DateTimeZone: Decodable {
            let dateTime: String?
            let timeZone: String?
        }
        struct OnlineMeeting: Decodable {
            let joinUrl: String?
        }
        struct EmailAddress: Decodable {
            let name: String?
            let address: String?
        }
        struct Organizer: Decodable {
            let emailAddress: EmailAddress?
        }
        struct Event: Decodable {
            let id: String
            let subject: String?
            let isOnlineMeeting: Bool?
            let onlineMeeting: OnlineMeeting?
            let start: DateTimeZone?
            let end: DateTimeZone?
            let organizer: Organizer?
            let webLink: String?
            let isOrganizer: Bool?
        }
        let value: [Event]
    }

    /// Parse one Graph `calendarView` payload (verbatim port of
    /// `parse_calendar_view` + `meeting_info`).
    static func parseCalendarView(_ data: Data) throws -> [MeetingItem] {
        let resp: CalendarViewPayload
        do {
            resp = try JSONDecoder().decode(CalendarViewPayload.self, from: data)
        } catch {
            throw CoreCallError.failed(
                "meetings: Failed to parse calendarView response: \(error)"
            )
        }
        return resp.value.map { e in
            let join = e.onlineMeeting?.joinUrl.flatMap { u in
                u.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : u
            }
            let subject = (e.subject ?? "").trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty ? "(no subject)" : e.subject!
            return MeetingItem(
                meetingId: e.id, subject: subject,
                start: e.start?.dateTime, end: e.end?.dateTime,
                joinURL: join,
                organizer: e.organizer?.emailAddress?.name,
                organizerEmail: e.organizer?.emailAddress?.address.flatMap {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
                },
                isOrganizer: e.isOrganizer ?? false,
                isOnline: e.isOnlineMeeting ?? false
            )
        }
    }

    static func meetings(limit: Int32, ctx: ReadContext) throws -> MeetingsResponse {
        let lim = limit <= 0 ? 20 : Int(limit)
        let token = try graphToken(
            profile: CoreLocal.activeProfileID(), code: "meetings", ctx: ctx
        )
        let path = calendarViewPath(now: ctx.now(), days: 7, limit: lim)
        let data = try graphGET(path, code: "meetings", token: token, http: ctx.http)
        return MeetingsResponse(ok: true, meetings: try parseCalendarView(data))
    }

    // MARK: chats (native chat stack: CSA → chatsvcagg → chat service)

    static let csaConversations =
        "https://teams.microsoft.com/api/csa/api/v1/teams/users/ME/conversations"
    static let defaultChatService = "https://amer.ng.msg.teams.microsoft.com"
    static let defaultChatsvcagg = "https://chatsvcagg.teams.microsoft.com"
    static let csaClientVersion = "1416/1.0.0.2024050301"

    public static func chats(limit: Int32 = 20) throws -> ChatsResponse {
        try chats(limit: limit, ctx: production())
    }

    /// Chat list for one account profile (gap-g1 background poll: the
    /// inactive accounts' tokens load by profile, no active flip). Nil =
    /// the active profile (same as `chats(limit:)`).
    public static func chats(limit: Int32 = 20, profile: String?) throws -> ChatsResponse {
        try chats(limit: limit, profile: profile, ctx: production())
    }

    /// One further page of the chat list: `pageLink` is the previous
    /// page's `next_link` (the chat service `_metadata.backwardLink`).
    public static func chats(limit: Int32 = 20, profile: String? = nil, pageLink: String) throws -> ChatsResponse {
        try chats(limit: limit, profile: profile, pageLink: pageLink, ctx: production())
    }

    /// A next-page link is only followed when it is an https chat service
    /// conversations URL (the token goes with it, so never another host).
    /// Shape-only: the final send revalidates for the chat audience.
    static func isChatPageLink(_ link: String) -> Bool {
        guard let url = URL(string: link), url.scheme == "https",
              url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased(),
              host.hasSuffix(".teams.microsoft.com") || host.hasSuffix(".teams.microsoft.us"),
              url.path.hasSuffix("/conversations")
        else { return false }
        return true
    }

    /// Validated service URL (P2-B01): the base is gated for `service`
    /// (region-derived bases are server JSON — never trusted on receipt),
    /// every path element is its own segment (a breakout id fails closed,
    /// zero requests), and the query is built by URLComponents, never
    /// interpolated. Nil = fail closed (the caller sends nothing).
    static func serviceURL(
        base: String, service: CredentialedService,
        path: [String], query: [(String, String)] = []
    ) -> URL? {
        var b = base
        while b.hasSuffix("/") { b.removeLast() }
        guard (try? CredentialedOrigin.validated(b, for: service)) != nil,
              var comps = URLComponents(string: b),
              // Base SHAPE as well as origin: a server-provided base
              // carrying its own query/fragment must fail closed, never
              // merge attacker/ambient parameters into a credentialed URL.
              comps.query == nil, comps.fragment == nil
        else { return nil }
        var segments: [String] = []
        for p in path {
            guard let s = CredentialedOrigin.pathSegment(p) else {
                return nil
            }
            segments.append(s)
        }
        let prefix = comps.path.hasSuffix("/") && !comps.path.isEmpty
            ? String(comps.path.dropLast()) : comps.path
        comps.path = prefix + "/" + segments.joined(separator: "/")
        if !query.isEmpty {
            comps.queryItems = query.map {
                URLQueryItem(name: $0.0, value: $0.1)
            }
        }
        return comps.url
    }

    /// Region base URLs from the stored gtms JSON (verbatim port of
    /// `chat_service_url` / `chatsvcagg_url`; unparseable → defaults).
    static func regionGTMS(_ slots: TokenSlots) -> [String: String] {
        guard let raw = slots.regionGtms,
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data)
              as? [String: String]
        else { return [:] }
        return obj
    }

    static func chatServiceURL(_ slots: TokenSlots) -> String {
        regionGTMS(slots)["chatService"] ?? defaultChatService
    }

    static func chatsvcaggURL(_ slots: TokenSlots) -> String {
        regionGTMS(slots)["chatServiceAggregator"] ?? defaultChatsvcagg
    }

    /// Checked GET with explicit headers (mirrors `check_response`).
    /// The FINAL URL is validated for the credential's audience BEFORE any
    /// send (P2-B01): a region-derived base, a server page link or an
    /// interpolated id never bypasses the origin gate. Failure throws with
    /// zero requests recorded on the transport.
    static func checkedGET(
        _ urlString: String, code: String,
        headers: [String: String], http: any ReadFetcher,
        service: CredentialedService
    ) throws -> Data {
        guard let url = try? CredentialedOrigin.validated(
            urlString, for: service)
        else {
            throw CoreCallError.failed(
                "\(code): refusing credentialed GET (origin not allowed)")
        }
        // Route template + sanitized code only: raw URLs and bodies can
        // carry signed URLs, device secrets or user content.
        let route = Log.pathTemplate(urlString)
        let resp: ReadHTTPResponse
        do {
            resp = try http.get(url: url, headers: headers)
        } catch {
            throw CoreCallError.failed("\(code): GET \(route) failed: \(Log.sanitizedError(String(describing: error)))")
        }
        if resp.status == 401 {
            throw CoreCallError.failed(
                "\(code): 401 Unauthorized for \(route). Token may be invalid -- run 'teams-cli login'."
            )
        }
        if !(200 ... 299).contains(resp.status) {
            let errCode = Log.errorCode(from: resp.data)
            throw CoreCallError.failed(
                errCode.isEmpty ? "\(code): HTTP \(resp.status) for \(route)"
                    : "\(code): HTTP \(resp.status) for \(route): \(errCode)"
            )
        }
        return resp.data
    }

    static func csaGET(
        _ urlString: String, code: String,
        skype: String, http: any ReadFetcher
    ) throws -> Data {
        try checkedGET(
            urlString, code: code,
            headers: [
                "Authorization": "Bearer \(skype)",
                "x-ms-client-version": csaClientVersion,
            ],
            http: http, service: .csa
        )
    }

    static func chatGET(
        _ urlString: String, code: String,
        skype: String, http: any ReadFetcher
    ) throws -> Data {
        try checkedGET(
            urlString, code: code,
            headers: ["Authentication": "skypetoken=\(skype)"],
            http: http, service: .chat
        )
    }

    private struct ChatConversationsPayload: Decodable {
        struct ThreadProps: Decodable {
            let topic: String?
            let lastjoinat: LooseString?
            let lastleaveat: LooseString?
            let members: String?
            let threadType: String?
            let productThreadType: String?
            let hidden: LooseString?
            /// The owner created the thread (meeting organizer for
            /// meeting chats); the chat service's list form (CHATSYNC2b).
            let isCreator: LooseString?
            /// Creator MRI (the Teams worker's form of the same fact).
            let creator: String?
        }
        struct NativeMsg: Decodable {
            let id: String?
            let composetime: String?
            let originalarrivaltime: String?
            let imdisplayname: String?
            let content: String?
            let messagetype: String?
            let from: String?
        }
        struct Conversation: Decodable {
            let id: String?
            let threadProperties: ThreadProps?
            let lastMessage: NativeMsg?
            let properties: ConvProps?
        }
        /// Per-user conversation properties; `alerts` "false" = muted.
        struct ConvProps: Decodable {
            let alerts: String?
            let isemptyconversation: LooseString?
            let consumptionhorizon: String?
            /// Teams "Mark as unread" bookmark (CHATSYNC).
            let consumptionHorizonBookmark: String?
            /// Teams "Delete chat" stamp (epoch ms, string or number).
            let clearHistoryTime: LooseString?
            /// Meeting chats: JSON with the owner's `rsvpStatus`.
            let meetingInfo: String?
        }
        struct Metadata: Decodable {
            let backwardLink: String?
        }
        let conversations: [Conversation]?
        let _metadata: Metadata?
    }

    private struct ThreadMembersPayload: Decodable {
        struct Member: Decodable {
            let id: String?
        }
        let members: [Member]?
    }

    private struct ChatMessagesPayload: Decodable {
        struct Msg: Decodable {
            let id: String?
            let composetime: String?
            let originalarrivaltime: String?
            let imdisplayname: String?
            let content: String?
            let messagetype: String?
            let from: String?
        }
        let messages: [Msg]?
    }

    static func chats(
        limit: Int32, profile: String? = nil, pageLink: String? = nil, ctx: ReadContext
    ) throws -> ChatsResponse {
        let lim = limit <= 0 ? 20 : Int(limit)
        let profile = profile ?? CoreLocal.activeProfileID()
        let (skype, slots) = try skypeToken(
            profile: profile, code: "chats", ctx: ctx
        )
        let svc = chatServiceURL(slots)
        let agg = chatsvcaggURL(slots)
        // Three strategies, first success wins (verbatim order); the
        // last error propagates when all fail. Every attempt URL is built
        // from segments + query items and gated for its credential audience
        // (P2-B01): a hostile region base or page link yields no attempt
        // and zero requests instead of a token-bearing send.
        let listQuery = [("view", "mychats"), ("pageSize", "\(lim)")]
        var attempts: [(String, [String: String], CredentialedService)] = []
        if let csa = serviceURL(
            base: "https://teams.microsoft.com", service: .csa,
            path: ["api", "csa", "api", "v1", "teams", "users", "ME",
                   "conversations"],
            query: listQuery
        )?.absoluteString {
            attempts.append((
                csa,
                [
                    "Authorization": "Bearer \(skype)",
                    "x-ms-client-version": csaClientVersion,
                ],
                .csa
            ))
        }
        if let a = serviceURL(
            base: agg, service: .chat,
            path: ["api", "v2", "users", "ME", "conversations"],
            query: listQuery
        )?.absoluteString {
            attempts.append((
                a, ["Authentication": "skypetoken=\(skype)"], .chat
            ))
        }
        if let s = serviceURL(
            base: svc, service: .chat,
            path: ["v1", "users", "ME", "conversations"],
            query: listQuery
        )?.absoluteString {
            attempts.append((
                s, ["Authentication": "skypetoken=\(skype)"], .chat
            ))
        }
        if let pageLink {
            guard isChatPageLink(pageLink),
                  (try? CredentialedOrigin.validated(pageLink, for: .chat))
                      != nil
            else {
                throw CoreCallError.failed("chats: Unexpected next-page link")
            }
            attempts = [(
                pageLink, ["Authentication": "skypetoken=\(skype)"], .chat
            )]
        }
        guard !attempts.isEmpty else {
            throw CoreCallError.failed(
                "chats: refusing credentialed GET (origin not allowed)")
        }
        var lastError: Error?
        var data = Data()
        for (urlString, headers, service) in attempts {
            do {
                data = try checkedGET(
                    urlString, code: "chats",
                    headers: headers, http: ctx.http, service: service
                )
                lastError = nil
                break
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        let payload: ChatConversationsPayload
        do {
            payload = try JSONDecoder().decode(
                ChatConversationsPayload.self, from: data
            )
        } catch {
            throw CoreCallError.failed(
                "chats: Failed to parse conversations response: \(error)"
            )
        }
        let conversations = payload.conversations ?? []
        var items: [ChatItem] = []
        var needsMate: [(chat: Int, conv: Int)] = []
        var selfChat: Int?
        // Owner identity (cached whoami): resolved once, on first need.
        var meResolved = false
        var meValue: WhoamiResponse?
        func resolveMe() -> WhoamiResponse? {
            if !meResolved {
                meResolved = true
                meValue = try? whoami(profile: profile, ctx: ctx)
            }
            return meValue
        }
        // The owner's meeting-chat notification settings (CHATSYNC3 R1):
        // read on first need, so a page without an alerts-less meeting
        // chat costs nothing.
        var meetingSettings: ChatMuteRule.Settings?
        func meetingChatSettings() -> ChatMuteRule.Settings {
            if let meetingSettings { return meetingSettings }
            let s = ctx.meetingChatSettings.settings(profile: profile) {
                MeetingChatSettingsReader.read(chatService: svc, skype: skype, http: ctx.http)
            }
            meetingSettings = s
            return s
        }
        for (ci, conv) in conversations.enumerated() {
            let id = conv.id ?? ""
            if id.isEmpty { continue }
            let tp = conv.threadProperties
            if ChatListFilter.exclusion(
                id: id, threadType: tp?.threadType,
                productThreadType: tp?.productThreadType,
                hidden: tp?.hidden?.value, lastJoinAt: tp?.lastjoinat?.value,
                lastLeaveAt: tp?.lastleaveat?.value,
                isEmpty: conv.properties?.isemptyconversation?.value,
                hasLastMessage: conv.lastMessage != nil,
                clearHistoryTime: conv.properties?.clearHistoryTime?.value,
                lastMessageMs: Self.arrivalMs(id: conv.lastMessage?.id,
                                              time: conv.lastMessage?.originalarrivaltime ?? conv.lastMessage?.composetime)
            ) != nil { continue }
            if ChatListFilter.isSelfChat(id) { selfChat = items.count }
            let topicMissing = (conv.threadProperties?.topic ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if topicMissing, isOneToOneID(id) {
                needsMate.append((items.count, ci))
            }
            let msg = conv.lastMessage
            let preview = msg?.content.map { listPreview($0) }
            // A 1:1 never takes the owner's own name from their last
            // message (CHATSYNC S2): the mate pass names it.
            var senderName = msg?.imdisplayname
            if topicMissing, isOneToOneID(id), let oid = resolveMe()?.id, !oid.isEmpty,
               mriIsSelf(mriFromUserLink(msg?.from), selfOID: oid) {
                senderName = nil
            }
            // Unread filter seed: the read horizon against the last
            // message; unknown (nil) without a horizon or owner identity.
            let horizon = conv.properties?.consumptionhorizon
            var unread: Bool?
            if ChatListSeed.horizon(horizon) != nil, let oid = resolveMe()?.id, !oid.isEmpty {
                unread = ChatListSeed.isUnread(
                    horizon: horizon, lastMessageID: msg?.id,
                    lastMessageTime: msg?.originalarrivaltime ?? msg?.composetime,
                    messageType: msg?.messagetype,
                    fromOwner: mriIsSelf(mriFromUserLink(msg?.from), selfOID: oid))
            }
            // Teams mute (CHATSYNC2b, ChatMuteRule): `alerts` decides; a
            // meeting chat without it follows the owner's meeting-chat
            // notification settings (CHATSYNC3; Teams' defaults until read).
            let creatorSelf: Bool? = {
                if let v = tp?.isCreator?.value?.lowercased() { return v == "true" }
                guard let mri = tp?.creator, !mri.isEmpty, let oid = resolveMe()?.id, !oid.isEmpty else { return nil }
                return mriIsSelf(mri, selfOID: oid)
            }()
            let alerts = conv.properties?.alerts
            var muted = ChatMuteRule.explicitMute(alerts)
            if muted == nil, conv.properties != nil, ChatMuteRule.isMeetingChat(id) {
                muted = ChatMuteRule.isMuted(chatID: id, alerts: nil,
                                             meetingInfo: conv.properties?.meetingInfo,
                                             creatorIsSelf: creatorSelf ?? false,
                                             settings: creatorSelf == true ? .teamsDefault : meetingChatSettings())
            }
            items.append(ChatItem(
                chatId: id,
                name: conversationName(topic: conv.threadProperties?.topic, mate: nil, sender: senderName, chatID: id),
                is_group: id.contains("thread") || id.contains("meeting"),
                last_message_time: msg?.originalarrivaltime ?? msg?.composetime,
                last_message_sender: msg?.imdisplayname,
                last_message_preview: preview,
                muted: muted,
                unread: unread,
                read_horizon: horizon,
                read_bookmark: conv.properties?.consumptionHorizonBookmark,
                is_creator: creatorSelf
            ))
        }
        // Second pass: 1:1 mate names. Any failure keeps the first-pass
        // name — the list never fails here.
        let me = needsMate.isEmpty && selfChat == nil
            ? nil : resolveMe()
        // The chat with yourself reads "<your name> (You)", as in Teams.
        if let i = selfChat, let me,
           !me.display_name.trimmingCharacters(in: .whitespaces).isEmpty
        {
            let old = items[i]
            items[i] = ChatItem(
                chatId: old.chatId, name: "\(me.display_name) (You)",
                is_group: old.is_group,
                last_message_time: old.last_message_time,
                last_message_sender: old.last_message_sender,
                last_message_preview: old.last_message_preview,
                muted: old.muted,
                unread: old.unread, read_horizon: old.read_horizon,
                read_bookmark: old.read_bookmark, is_creator: old.is_creator
            )
        }
        if !needsMate.isEmpty, let me {
            for (chatIdx, convIdx) in needsMate {
                let chatID = items[chatIdx].chatId
                if let mate = resolveMateName(
                    chatID: chatID, selfOID: me.id,
                    skype: skype, svc: svc, ctx: ctx
                ) ?? mateDisplayName(chatID: chatID, selfOID: me.id, profile: profile, ctx: ctx) {
                    let conv = conversations[convIdx]
                    let renamed = conversationName(
                        topic: conv.threadProperties?.topic, mate: mate,
                        sender: nil, chatID: chatID
                    )
                    let old = items[chatIdx]
                    items[chatIdx] = ChatItem(
                        chatId: old.chatId, name: renamed,
                        is_group: old.is_group,
                        last_message_time: old.last_message_time,
                        last_message_sender: old.last_message_sender,
                        last_message_preview: old.last_message_preview,
                        muted: old.muted,
                unread: old.unread, read_horizon: old.read_horizon,
                read_bookmark: old.read_bookmark, is_creator: old.is_creator
                    )
                }
            }
        }
        let next = payload._metadata?.backwardLink ?? ""
        return ChatsResponse(
            ok: true, chats: items,
            next_link: next.isEmpty || conversations.isEmpty ? nil : next
        )
    }

    /// Chat mentions from the activity feed (`48:notifications`, newest
    /// 50 items; a read-only GET that moves no read state). Feeds the
    /// Mentions filter seed (ChatListSeed.mentionedChats).
    public static func mentionActivity() throws -> [MentionActivity] {
        try mentionActivity(profile: CoreLocal.activeProfileID(), ctx: production())
    }

    static func mentionActivity(profile: String, ctx: ReadContext) throws -> [MentionActivity] {
        let (skype, slots) = try skypeToken(profile: profile, code: "mentions", ctx: ctx)
        // P2-B01: the chat id is its own segment; a breakout fails closed.
        guard let url = serviceURL(
            base: chatServiceURL(slots), service: .chat,
            path: ["v1", "users", "ME", "conversations", "48:notifications",
                   "messages"],
            query: [("pageSize", "50")]
        )?.absoluteString else {
            throw CoreCallError.failed(
                "mentions: refusing credentialed GET (origin not allowed)")
        }
        let data = try chatGET(
            url, code: "mentions", skype: skype, http: ctx.http)
        return try ChatListSeed.parseMentionActivity(data)
    }

    /// The Activity feed: newest 50 `48:notifications` items as rows
    /// (read-only GET; never touches the feed's read horizon).
    public static func activityFeed() throws -> [ActivityItem] {
        try activityFeed(profile: CoreLocal.activeProfileID(), ctx: production())
    }

    static func activityFeed(profile: String, ctx: ReadContext) throws -> [ActivityItem] {
        let (skype, slots) = try skypeToken(profile: profile, code: "activity", ctx: ctx)
        // P2-B01: the conversation id is its own segment; a breakout fails
        // closed with zero requests.
        guard let url = serviceURL(
            base: chatServiceURL(slots), service: .chat,
            path: ["v1", "users", "ME", "conversations",
                   ActivityFeed.conversationID, "messages"],
            query: [("pageSize", "50")]
        )?.absoluteString else {
            throw CoreCallError.failed(
                "activity: refusing credentialed GET (origin not allowed)")
        }
        let data = try chatGET(
            url, code: "activity", skype: skype, http: ctx.http)
        return try ActivityFeed.parse(data)
    }

    /// Row preview for a last message: the stripped text, or "Sent an
    /// image" when the message is only an inline image (as in Teams).
    static func listPreview(_ content: String) -> String {
        let text = stripHTML(content)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           content.range(of: "<img", options: .caseInsensitive) != nil
        {
            // Stickers name their label; plain photos keep "Sent an image".
            if let st = MessageRender.stickerPreview(forRaw: content) { return truncatePreview(st) }
            return "Sent an image"
        }
        return truncatePreview(text)
    }

    /// Mate display name for a 1:1 chat (verbatim port of
    /// `resolve_mate_name`): exactly one non-self roster MRI with at
    /// least one message, else nil.
    static func resolveMateName(
        chatID: String, selfOID: String,
        skype: String, svc: String, ctx: ReadContext
    ) -> String? {
        // P2-B01: the chat id is its own segment — a breakout (or a
        // hostile region base) fails closed with zero requests.
        guard let membersURL = serviceURL(
            base: svc, service: .chat,
            path: ["v1", "threads", chatID, "members"]
        )?.absoluteString,
            let pageURL = serviceURL(
                base: svc, service: .chat,
                path: ["v1", "users", "ME", "conversations", chatID,
                       "messages"],
                query: [("pageSize", "25")]
            )?.absoluteString
        else { return nil }
        guard let membersData = try? chatGET(
            membersURL, code: "chats",
            skype: skype, http: ctx.http
        ),
            let members = try? JSONDecoder().decode(
                ThreadMembersPayload.self, from: membersData
            )
        else { return nil }
        let mates = (members.members ?? []).compactMap(\.id)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .filter { !mriIsSelf($0, selfOID: selfOID) }
        guard mates.count == 1 else { return nil }
        let mate = mates[0].lowercased()
        guard let pageData = try? chatGET(
            pageURL,
            code: "chats", skype: skype, http: ctx.http
        ),
            let page = try? JSONDecoder().decode(
                ChatMessagesPayload.self, from: pageData
            )
        else { return nil }
        // Wire is newest-first; oldest-first, then newest match wins.
        for msg in (page.messages ?? []).reversed() {
            let msgtype = msg.messagetype ?? ""
            guard messageTypeKept(msgtype) else { continue }
            let sender = (msg.imdisplayname ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "?" : msg.imdisplayname!
            let mri = mriFromUserLink(msg.from)
            guard mri.lowercased() == mate else { continue }
            guard !sender.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  sender != "?"
            else { continue }
            let body = splitReplyQuote(msg.content ?? "")
            let text = stripHTML(body)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || hasImage(msg.content ?? "")
                || hasCardPayload(msg.content ?? "")
            else { continue }
            return sender
        }
        return nil
    }

    /// CHATSYNC S2: the 1:1 mate's directory name when the mate has not
    /// written in the newest page (only the owner has, or every message
    /// was deleted). Teams names these chats from the roster the same
    /// way. The mate is the other object id in the 1:1 id
    /// (`19:<oid>_<oid>@unq.gbl.spaces`); Graph `/users/{oid}` needs
    /// User.ReadBasic.All (granted). Any failure is nil (first-pass name
    /// stays).
    static func mateDisplayName(chatID: String, selfOID: String, profile: String, ctx: ReadContext) -> String? {
        guard let mate = mateOID(chatID: chatID, selfOID: selfOID),
              let token = try? graphToken(profile: profile, code: "chats", ctx: ctx),
              let data = try? graphGET("/users/\(mate)?$select=displayName", code: "chats", token: token, http: ctx.http),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = (obj["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty
        else { return nil }
        return name
    }

    /// The other member's object id from a 1:1 id, or nil when the id
    /// does not carry exactly one non-self id of that shape.
    static func mateOID(chatID: String, selfOID: String) -> String? {
        guard isOneToOneID(chatID), let at = chatID.firstIndex(of: "@") else { return nil }
        let body = chatID[chatID.index(chatID.startIndex, offsetBy: 3)..<at]
        let ids = body.split(separator: "_").map(String.init)
        guard ids.count == 2 else { return nil }
        let others = ids.filter { $0.lowercased() != selfOID.lowercased() }
        guard others.count == 1, let o = others.first,
              o.count == 36, o.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        return o
    }

    /// Arrival time (ms) of a list's last message: its id, else its time.
    static func arrivalMs(id: String?, time: String?) -> Int64? {
        if let id, let v = Int64(id), v > 0 { return v }
        return time.flatMap(ChatListFormat.parse).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }

    // MARK: chat naming + text (verbatim ports from ost chat.rs)

    /// 1:1-shaped thread ids (`19:…@unq.…`).
    static func isOneToOneID(_ chatID: String) -> Bool {
        chatID.hasPrefix("19:") && !chatID.contains("@thread")
            && !chatID.contains("meeting")
    }

    /// Display name: topic → mate → last sender → system label.
    static func conversationName(
        topic: String?, mate: String?, sender: String?, chatID: String
    ) -> String {
        if let topic,
           !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return topic
        }
        if let mate,
           !mate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return mate
        }
        if let sender,
           !sender.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return sender
        }
        return systemLabelFor(chatID)
    }

    /// Human label for a chat with no topic, mate, or sender.
    static func systemLabelFor(_ chatID: String) -> String {
        if chatID.hasPrefix("48:") {
            let rest = String(chatID.dropFirst(3))
            guard let first = rest.first else { return "[System chat]" }
            return first.uppercased() + rest.dropFirst()
        }
        if chatID.contains("meeting") { return "[Meeting chat]" }
        if chatID.contains("@thread") { return "[Group chat]" }
        if chatID.hasPrefix("19:") { return "[Direct message]" }
        return "[Chat]"
    }

    /// Block-level tags yield one pending space; inline tags vanish.
    static let blockTags: Set<String> = [
        "p", "div", "br", "section", "article", "header", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "dl",
        "dt", "dd", "table", "tr", "td", "th", "blockquote", "pre", "hr",
    ]

    static func tagName(_ body: String) -> String {
        let b = body.hasPrefix("/") ? String(body.dropFirst()) : body
        let end = b.firstIndex(where: { $0.isWhitespace || $0 == "/" })
            ?? b.endIndex
        return String(b[..<end])
    }

    /// Spacing-aware HTML strip (verbatim port of `strip_html`).
    static func stripHTML(_ html: String) -> String {
        var result = ""
        result.reserveCapacity(html.count)
        var tag = ""
        var inTag = false
        var pendingSpace = false
        for ch in html {
            if inTag {
                if ch == ">" {
                    inTag = false
                    if blockTags.contains(tagName(tag).lowercased()) {
                        pendingSpace = true
                    }
                    tag = ""
                } else {
                    tag.append(ch)
                }
            } else if ch == "<" {
                inTag = true
            } else {
                if pendingSpace {
                    pendingSpace = false
                    if !result.isEmpty,
                       !(result.last?.isWhitespace ?? false),
                       !ch.isWhitespace
                    {
                        result.append(" ")
                    }
                }
                result.append(ch)
            }
        }
        return result
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    /// Preview cut: byte length > 80 → cut at the last char boundary
    /// at byte offset ≤ 77 + "..." (verbatim port).
    static func truncatePreview(_ text: String) -> String {
        guard text.utf8.count > 80 else { return text }
        var end = text.startIndex
        var offset = 0
        for idx in text.indices {
            if offset <= 77 {
                end = idx
            } else {
                break
            }
            offset += text[idx].utf8.count
        }
        return String(text[..<end]) + "..."
    }

    /// Sender MRI from a message `from` user link (verbatim port).
    static func mriFromUserLink(_ from: String?) -> String {
        // components (not split): a trailing "/" yields "" like rsplit.
        let seg = (from ?? "").components(separatedBy: "/").last?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if seg.isEmpty { return "" }
        return seg.removingPercentEncoding ?? seg
    }

    /// True when `mri` names the signed-in user: parsed-principal
    /// equality, never a suffix guess. Each side reduces to its orgid
    /// object id when it parses (`8:orgid:<oid>` vs a bare Graph oid
    /// still match); anything else compares exactly (case-insensitive).
    /// A short oid that merely ends another principal's MRI no longer
    /// reads as self.
    static func mriIsSelf(_ mri: String, selfOID: String) -> Bool {
        guard let m = RosterOwnership.normalized(mri),
              let o = RosterOwnership.normalized(selfOID)
        else { return false }
        return m == o
    }

    static func messageTypeKept(_ messagetype: String) -> Bool {
        if !messagetype.contains("Text"), !messagetype.contains("RichText") {
            return false
        }
        if messagetype.contains("Media_"), !messagetype.contains("Media_Card") {
            return false
        }
        return true
    }

    static func hasCardPayload(_ html: String) -> Bool {
        let lower = html.lowercased()
        return lower.contains("<attachment")
            || lower.contains("o365connector")
            || lower.contains("adaptivecard")
            || lower.contains("messagecard")
            || lower.contains("application/vnd.microsoft")
    }

    static func hasImage(_ html: String) -> Bool {
        html.lowercased().contains("<img")
    }

    /// Split the `<quote>` block; returns the reply body (verbatim port
    /// of `split_reply_quote`, id discarded — chats list needs no parent).
    static func splitReplyQuote(_ content: String) -> String {
        guard let open = content.range(of: "<quote") else { return content }
        let rest = content[open.lowerBound...]
        guard let tagEnd = rest.firstIndex(of: ">") else { return content }
        let afterTag = rest[rest.index(after: tagEnd)...]
        guard let close = afterTag.range(of: "</quote>") else { return content }
        return String(content[..<open.lowerBound]) + String(afterTag[close.upperBound...])
    }
}
