// LaterB18.swift — R14 om-later-b18: device-code auth in Swift.
//
// Verbatim port of `device_start_json{,_for}` + `device_poll_json`
// (rust/ostmac-core/src/lib.rs:132-360): same endpoints/forms, same
// PendingSession map semantics (`dc-<now>-<n>` ids), same save +
// best-effort derived fan-out via TokenRefresh (the Swift
// `oauth::refresh_for`), same error codes. Network runs through the
// injected TokenRefreshFetcher (URLSession in production, stub in
// tests); persistence through the injected TokenStore (keychain+TOML
// PersistentTokenStore in production, memory in tests).
//
// One documented deviation: Rust cleared the Rust-side whoami cache
// on poll-complete; no FFI to it remains, so only the Swift cache is
// cleared (the UI path). Rust readers (calls.rs display names) refresh
// on next sign-out/miss. Auth-critical: never log token values.
import Foundation

/// Device-code sign-in (was `ostmac_device_start{,_for}`, `ostmac_device_poll`).
public enum DeviceAuth {
    // MARK: - Pending sessions (port of Rust `sessions()` map)

    struct Pending: Sendable {
        let deviceCode: String
        let tokenURL: String
        let clientID: String
        let createdAt: UInt64
        let expiresIn: UInt64
        var interval: UInt64
        let profile: String
        /// Per-profile logout generation, stamped by `Sessions.insert`. A
        /// completion whose epoch no longer matches was superseded by a
        /// logout (or a newer login) and must not persist tokens.
        let epoch: UInt64

        init(
            deviceCode: String, tokenURL: String, clientID: String,
            createdAt: UInt64, expiresIn: UInt64, interval: UInt64,
            profile: String, epoch: UInt64 = 0
        ) {
            self.deviceCode = deviceCode
            self.tokenURL = tokenURL
            self.clientID = clientID
            self.createdAt = createdAt
            self.expiresIn = expiresIn
            self.interval = interval
            self.profile = profile
            self.epoch = epoch
        }
    }

    /// Process-wide pending map. Lock-guarded like the Rust Mutex; ids
    /// match Rust `new_session_id` (`dc-<now>-<n>`, counter from 1).
    enum Sessions {
        private static let lock = NSLock()
        private static var map: [String: Pending] = [:]
        private static var counter: UInt64 = 1
        /// In-flight poll network calls, for per-session single-flight.
        private static var inFlight: Set<String> = []
        /// Logout/login generation per normalized profile. Bumped on
        /// every drop so completions started before it abort at commit.
        private static var epoch: [String: UInt64] = [:]

        /// True when the session's device code has lapsed (overflow-safe).
        /// The boundary is inclusive (`>=`): at `createdAt + expiresIn`
        /// the code is dead. A clock that moved backward (`now <
        /// createdAt`) also reads expired — fail closed instead of
        /// extending the session.
        static func expired(_ p: Pending, now: UInt64) -> Bool {
            now < p.createdAt || now - p.createdAt >= p.expiresIn
        }

        /// Register a pending session. A new start supersedes other pending
        /// sessions for the same profile: only the newest login may persist
        /// tokens (P2-B04). When `expectedEpoch` is given (device-start's
        /// pre-network generation), a moved generation — logout or newer
        /// login during the start request — refuses the insert (nil) instead
        /// of planting a live session under the new epoch.
        static func insert(
            _ p: Pending, now: UInt64, expectedEpoch: UInt64? = nil
        ) -> String? {
            lock.lock(); defer { lock.unlock() }
            let target = TomlConfig.normalize(p.profile)
            if let expected = expectedEpoch,
               (epoch[target] ?? 0) != expected
            {
                return nil
            }
            map = map.filter { $0.value.profile != target }
            inFlight = inFlight.filter { map[$0] != nil }
            let id = "dc-\(now)-\(counter)"
            counter += 1
            map[id] = Pending(
                deviceCode: p.deviceCode, tokenURL: p.tokenURL,
                clientID: p.clientID, createdAt: p.createdAt,
                expiresIn: p.expiresIn, interval: p.interval,
                profile: target, epoch: epoch[target] ?? 0
            )
            return id
        }

        static func get(_ id: String) -> Pending? {
            lock.lock(); defer { lock.unlock() }
            return map[id]
        }

        /// Commit-time validation: the session must still exist with the
        /// same device code and the same profile epoch it started with.
        /// Anything else means a logout/drop (or a newer login) superseded
        /// the in-flight copy.
        static func validate(_ id: String, against p: Pending) -> Pending? {
            lock.lock(); defer { lock.unlock() }
            guard let cur = map[id],
                  cur.deviceCode == p.deviceCode,
                  cur.epoch == p.epoch
            else { return nil }
            return cur
        }

        /// Compare-and-commit under the logout owner (P2-B04): re-validate
        /// the session AND run the write while holding the sessions lock, so
        /// a logout cannot interleave between validation and persistence.
        /// The commit closure must be synchronous and must not re-enter
        /// `Sessions` (the store layer never does). Returns false when
        /// superseded — the caller must then write/clear/report nothing.
        static func commitIfCurrent(
            _ id: String, against p: Pending, commit: () throws -> Void
        ) throws -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard let cur = map[id],
                  cur.deviceCode == p.deviceCode,
                  cur.epoch == p.epoch
            else { return false }
            try commit()
            return true
        }

        /// Logout owner (P2-B03/P2-B04): drop the profile's pending sessions,
        /// bump its generation, and clear its token store — all under the
        /// sessions lock, so an in-flight commit cannot land between the
        /// drop and the clear. A store-clear failure throws: sign-out reports
        /// failure, never a clean logout with credentials still on disk.
        static func logout(profile: String, store: any TokenStore) throws {
            let target = TomlConfig.normalize(profile)
            lock.lock(); defer { lock.unlock() }
            map = map.filter { $0.value.profile != target }
            inFlight = inFlight.filter { map[$0] != nil }
            let (next, overflow) = (epoch[target] ?? 0).addingReportingOverflow(1)
            epoch[target] = overflow ? UInt64.max : next
            try store.clear(profile: target)
        }

        /// Single-flight: nil while another poll for this session awaits
        /// the network; the caller must return pending without firing.
        static func beginPoll(_ id: String) -> Pending? {
            lock.lock(); defer { lock.unlock() }
            guard map[id] != nil, !inFlight.contains(id) else { return nil }
            inFlight.insert(id)
            return map[id]
        }

        static func endPoll(_ id: String) {
            lock.lock(); defer { lock.unlock() }
            inFlight.remove(id)
        }

        /// RFC 8628 §3.5 backoff: +5s on this and subsequent polls.
        /// Saturates at `maxInterval` instead of overflowing.
        static func noteBackoff(_ id: String) -> UInt64? {
            lock.lock(); defer { lock.unlock() }
            guard var cur = map[id] else { return nil }
            let (next, overflow) = cur.interval.addingReportingOverflow(5)
            cur.interval = min(overflow ? UInt64.max : next, maxInterval)
            map[id] = cur
            return cur.interval
        }

        static func remove(_ id: String) {
            lock.lock(); defer { lock.unlock() }
            map.removeValue(forKey: id)
            inFlight.remove(id)
        }

        /// Drop entries whose device code lapsed. Runs at the top of start
        /// and poll so abandoned sessions (e.g. after a cancelled UI that
        /// never removed its entry) cannot accumulate.
        static func prune(now: UInt64) {
            lock.lock(); defer { lock.unlock() }
            for (id, p) in map where expired(p, now: now) {
                map.removeValue(forKey: id)
                inFlight.remove(id)
            }
        }

        /// Current logout/login generation for one profile (P2-B05 read
        /// isolation: core read-coalescer keys carry it so a logout→login
        /// rotation never shares a slot with a pre-logout flight).
        static func epoch(for profile: String) -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            return epoch[TomlConfig.normalize(profile)] ?? 0
        }

        /// Sign-out path (was the `retain` in `sign_out_json_for`).
        /// Normalizes like the Rust `target` compare. Bumps the profile
        /// epoch so in-flight copies abort at commit time.
        static func drop(profile: String) {
            let target = TomlConfig.normalize(profile)
            lock.lock(); defer { lock.unlock() }
            map = map.filter { $0.value.profile != target }
            inFlight = inFlight.filter { map[$0] != nil }
            let (next, overflow) = (epoch[target] ?? 0).addingReportingOverflow(1)
            epoch[target] = overflow ? UInt64.max : next
        }
    }

    /// Cap for backed-off poll intervals (server-sent interval + 5s per
    /// slow_down/timeout). The device-code expiry deadline bounds the loop
    /// regardless; this only keeps a hostile interval out of the sleep.
    static let maxInterval: UInt64 = 3600

    /// Cap for the stored device-code lifetime. The returned `expires_in`
    /// Int was already clamped; the session itself was not, so an absurd
    /// server value kept the session (and its prune immunity) alive
    /// indefinitely. Lifetimes past this are a server error, not a lease.
    static let maxExpiresIn: UInt64 = 3600

    /// Clamp a server lifetime into a sane session bound.
    static func clampedExpiresIn(_ v: UInt64) -> UInt64 {
        min(v, maxExpiresIn)
    }

    /// Clamp a server interval into a sane poll cadence.
    static func clampedInterval(_ v: UInt64) -> UInt64 {
        min(max(v, 1), maxInterval)
    }

    /// Checked UInt64 → Int for wire values. Falls back instead of
    /// trapping on absurd server values.
    static func checkedInt(_ v: UInt64, fallback: Int) -> Int {
        v <= UInt64(Int.max) ? Int(v) : fallback
    }

    /// Terminal device-flow refusals worth naming (RFC 8628 §3.5 plus
    /// the common verification-code failures). The poll `error` field is
    /// server-controlled: anything outside this set maps to the fixed
    /// `unknown` category instead of a character-filtered echo (a filter
    /// passes secrets through; a category cannot).
    private static let terminalCodes: Set<String> = [
        "access_denied", "expired_token", "bad_verification_code",
        "code_expired", "invalid_grant", "invalid_request",
        "unauthorized_client",
    ]

    static func terminalCategory(_ code: String) -> String {
        terminalCodes.contains(code) ? code : "unknown"
    }

    /// Strict application/x-www-form-urlencoded encoding: every byte
    /// outside the unreserved set is %XX (RFC 3986 §2.3). In particular a
    /// literal `+` in a value becomes `%2B` (never a bare `+`, which a
    /// server would decode as a space). Generic URL query builders must
    /// not be used here.
    static func formEncode(_ pairs: [(String, String)]) -> Data {
        func enc(_ s: String) -> String {
            var out = ""
            out.reserveCapacity(s.utf8.count)
            for b in s.utf8 {
                switch b {
                case 0x41 ... 0x5A, 0x61 ... 0x7A, 0x30 ... 0x39,
                     0x2D, 0x5F, 0x2E, 0x7E:
                    out.append(Character(UnicodeScalar(b)))
                case 0x20:
                    out += "%20"
                default:
                    out += String(format: "%%%02X", b)
                }
            }
            return out
        }
        return Data(pairs.map { "\(enc($0.0))=\(enc($0.1))" }
            .joined(separator: "&").utf8)
    }

    // MARK: - Production defaults

    static func productionStore() throws -> PersistentTokenStore {
        try PersistentTokenStore(blob: KeychainTokenStore(), configDir: nil)
    }

    // MARK: - Start (port of `device_start_json_for`)

    /// Device-code start for one profile. `store` is unused here (start
    /// is network + session map only) but kept for call symmetry.
    public static func deviceStart(
        profile: String,
        store _: any TokenStore,
        fetcher: any TokenRefreshFetcher,
        now: @Sendable @escaping () -> UInt64 = { TokenStatus.nowSecs() }
    ) async throws -> DeviceStart {
        let target = TomlConfig.normalize(profile)
        // Bind this start to the pre-network generation: a logout (or a
        // newer login) during the device-code request must not plant a live
        // session under the new epoch (P2-B04). Generation owner: the
        // sessions epoch (shared with the P2-B05 read-isolation keys).
        let gen = Sessions.epoch(for: target)
        Sessions.prune(now: now())
        guard let url = URL(string: AuthEndpoints.deviceCodeURL) else {
            throw CoreCallError.failed("device_start: bad devicecode URL")
        }
        let body = formEncode([
            ("client_id", AuthEndpoints.clientID),
            ("scope", AuthEndpoints.deviceCodeScope),
        ])
        let resp: TokenHTTPResponse
        do {
            resp = try await fetcher.post(
                url: url,
                headers: ["Content-Type": "application/x-www-form-urlencoded"],
                body: body
            )
        } catch {
            throw CoreCallError.failed(
                "device_start: devicecode request: \(Log.sanitizedError(String(describing: error)))"
            )
        }
        // Parse first, then status (Rust order: `resp.json()` before
        // `is_success`, so a non-JSON error body reports parse, not http).
        guard let obj = try? JSONSerialization.jsonObject(with: bodyData(resp))
            as? [String: Any]
        else {
            throw CoreCallError.failed("device_start: devicecode parse: body is not JSON")
        }
        guard (200 ... 299).contains(resp.status) else {
            // Code only: the body can carry user codes, URIs or secrets.
            throw CoreCallError.failed(
                "device_start: devicecode http \(resp.status): \(Log.errorCode(from: bodyData(resp)))"
            )
        }
        func get(_ k: String) throws -> String {
            // Required keys must be present AND nonblank: an empty
            // device/user code or verification URI can never complete a
            // ceremony (deliberate deviation from the Rust `get`, which
            // passes empty strings through).
            guard let s = obj[k] as? String,
                  !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw CoreCallError.failed("device_start: devicecode missing \(k)")
            }
            return s
        }
        // All required keys validated BEFORE insert (Rust order: the
        // `get` closure runs before `lock_sessions().insert`).
        let deviceCode = try get("device_code")
        let userCode = try get("user_code")
        let verificationURI = try get("verification_uri")
        // Checked conversions: absurd server values fall back instead of
        // trapping, the cadence is clamped before it reaches a sleep,
        // and the stored lifetime is clamped too (not just the
        // returned Int).
        let expiresIn = clampedExpiresIn(u64(obj["expires_in"]) ?? 900)
        let interval = clampedInterval(u64(obj["interval"]) ?? 5)
        let started = now()
        guard let id = Sessions.insert(
            Pending(
                deviceCode: deviceCode,
                tokenURL: AuthEndpoints.tokenURL,
                clientID: AuthEndpoints.clientID,
                createdAt: started,
                expiresIn: expiresIn,
                interval: interval,
                profile: target
            ),
            now: started, expectedEpoch: gen
        ) else {
            throw CoreCallError.failed(
                "no_session: superseded by logout or newer login"
            )
        }
        return DeviceStart(
            ok: true,
            session: id,
            verification_uri: verificationURI,
            user_code: userCode,
            message: obj["message"] as? String ?? "",
            expires_in: checkedInt(expiresIn, fallback: 900),
            interval: checkedInt(interval, fallback: 5)
        )
    }

    // MARK: - Poll (port of `device_poll_json`)

    public static func devicePoll(
        session: String,
        store: any TokenStore,
        fetcher: any TokenRefreshFetcher,
        now: @Sendable @escaping () -> UInt64 = { TokenStatus.nowSecs() }
    ) async throws -> DevicePoll {
        let seen = now()
        guard Sessions.get(session) != nil else {
            throw CoreCallError.failed("no_session: unknown or finished session")
        }
        // Our own expiry keeps its error (prune would otherwise report it
        // as unknown); other lapsed sessions are collected here.
        if let ours = Sessions.get(session), Sessions.expired(ours, now: seen) {
            Sessions.remove(session)
            throw CoreCallError.failed(
                "device_expired: device code expired; start again"
            )
        }
        Sessions.prune(now: seen)
        // Single-flight: a second poll for the same session while one is
        // already awaiting the network returns pending without firing. A
        // nil here must NOT conflate "already polling" with "session
        // removed" (a logout/drop between the get above and here): a
        // gone session is no_session, never another pending.
        guard let p = Sessions.beginPoll(session) else {
            guard Sessions.get(session) != nil else {
                throw CoreCallError.failed(
                    "no_session: unknown or finished session"
                )
            }
            let cur = Sessions.get(session)?.interval ?? 5
            return DevicePoll(
                ok: true, status: "pending",
                interval: checkedInt(cur, fallback: 5), tokens: nil
            )
        }
        defer { Sessions.endPoll(session) }
        guard let url = URL(string: p.tokenURL) else {
            Sessions.remove(session)
            throw CoreCallError.failed("device_poll: bad token URL")
        }
        let form = formEncode([
            ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
            ("device_code", p.deviceCode),
            ("client_id", p.clientID),
        ])
        // Transport and parse failures are transient: pending with a
        // backed-off interval (connection-timeout frequency reduction).
        // Only a terminal error code fails the flow. Cancellation is
        // never converted into pending — the cancelled poll must die.
        let resp: TokenHTTPResponse?
        do {
            resp = try await fetcher.post(
                url: url,
                headers: ["Content-Type": "application/x-www-form-urlencoded"],
                body: form
            )
        } catch {
            if error is CancellationError { throw error }
            let backoff = Sessions.noteBackoff(session) ?? p.interval
            return DevicePoll(
                ok: true, status: "pending",
                interval: checkedInt(backoff, fallback: 5), tokens: nil
            )
        }
        guard let parsed = try? JSONSerialization.jsonObject(
            with: bodyData(resp!)
        ) as? [String: Any] else {
            let backoff = Sessions.noteBackoff(session) ?? p.interval
            return DevicePoll(
                ok: true, status: "pending",
                interval: checkedInt(backoff, fallback: 5), tokens: nil
            )
        }
        let obj = parsed
        // The device code can lapse while the poll awaited the network:
        // re-check with a fresh clock before anything may complete.
        if Sessions.expired(p, now: now()) {
            Sessions.remove(session)
            throw CoreCallError.failed(
                "device_expired: device code expired; start again"
            )
        }
        let okStatus = (200 ... 299).contains(resp!.status)
        // Strict success: HTTP success AND a nonblank token. A blank
        // (or whitespace-only) token is absence, never a credential (it
        // must not reach signed_in). Canonical blank rule shared with
        // the status/refresh gates (msg-p2a row 2/4).
        if okStatus, let tok = obj["access_token"] as? String,
           !CredentialText.isBlank(tok)
        {
            // Commit-time validation: a logout/drop (or a newer login for
            // the same profile) during the await supersedes this copy, so
            // it must not persist anything.
            guard Sessions.validate(session, against: p) != nil else {
                throw CoreCallError.failed(
                    "no_session: superseded by logout or newer login"
                )
            }
            try await complete(
                pending: p, session: session, body: obj, accessToken: tok,
                store: store, fetcher: fetcher, now: now
            )
            let tokens = store.status(profile: p.profile).tokens
            return DevicePoll(
                ok: true, status: "complete", interval: nil, tokens: tokens
            )
        }
        let code = obj["error"] as? String ?? "unknown"
        switch code {
        case "authorization_pending":
            let cur = Sessions.get(session)?.interval ?? p.interval
            return DevicePoll(
                ok: true, status: "pending",
                interval: checkedInt(cur, fallback: 5), tokens: nil
            )
        case "slow_down":
            // RFC 8628 §3.5: +5s on this and subsequent polls.
            let next = Sessions.noteBackoff(session) ?? p.interval
            return DevicePoll(
                ok: true, status: "pending",
                interval: checkedInt(next, fallback: 5), tokens: nil
            )
        default:
            // Transient HTTP failures (5xx/429) without a token stay
            // pending with backoff; terminal error codes fail the flow.
            // A non-success status carrying a token is malformed, never a
            // completion.
            let transient = resp!.status == 429
                || (500 ... 599).contains(resp!.status)
            if transient {
                let backoff = Sessions.noteBackoff(session) ?? p.interval
                return DevicePoll(
                    ok: true, status: "pending",
                    interval: checkedInt(backoff, fallback: 5), tokens: nil
                )
            }
            Sessions.remove(session)
            // Fixed category only: the raw JSON can carry device secrets
            // and user content, so even the description stays out — and
            // the code itself is server-controlled text, so only known
            // terminal refusals pass through by name. Anything else is
            // "unknown" (the HTTP status above already says 4xx/terminal).
            throw CoreCallError.failed(
                "device_poll: \(Self.terminalCategory(code))"
            )
        }
    }

    /// Save AAD tokens + best-effort derived fan-out (Rust: save_to +
    /// `let _ = refresh_for`). Write-through failure is loud (`token_save`).
    /// The new token set is built FRESH from this exchange: a prior
    /// principal's refresh/derived tokens are never merged in. If the
    /// exchange (or the later refresh) is incomplete, the profile holds
    /// only what this login proved — never a mixed-principal set.
    private static func complete(
        pending p: Pending,
        session: String,
        body: [String: Any],
        accessToken: String,
        store: any TokenStore,
        fetcher: any TokenRefreshFetcher,
        now: @Sendable @escaping () -> UInt64
    ) async throws {
        let at = now()
        var slots = TokenSlots()
        slots.accessToken = StoredTokenValue(
            token: accessToken, now: at, expiresIn: u64(body["expires_in"])
        )
        if let rt = body["refresh_token"] as? String,
           !CredentialText.isBlank(rt)
        {
            slots.refreshToken = rt
        }
        // Compare-and-commit under the logout owner: the session is
        // re-validated AND the tokens are written while holding the sessions
        // lock, so a logout cannot slip between validation and save (P2-B04).
        // A superseded commit writes nothing and reports nothing complete.
        let committed: Bool
        do {
            committed = try Sessions.commitIfCurrent(session, against: p) {
                try store.save(slots, profile: p.profile)
            }
        } catch {
            throw CoreCallError.failed("token_save: \(error)")
        }
        guard committed else {
            Sessions.remove(session)
            throw CoreCallError.failed(
                "no_session: superseded by logout or newer login"
            )
        }
        // Best-effort derived tokens (each warns, never fails login). The
        // refresh aborts without writing when it no longer owns the current
        // credential generation (P2-B04).
        _ = try? await TokenRefresh.refresh(
            profile: p.profile, store: store, fetcher: fetcher, now: now
        )
        // A logout/login during the fan-out removed this session: a stale
        // completion must not clear the new owner's caches (P2-B04).
        guard Sessions.get(session) != nil else {
            throw CoreCallError.failed(
                "no_session: superseded by logout or newer login"
            )
        }
        Sessions.remove(session)
        CoreReads.whoamiCacheClear(profile: p.profile)
        CoreReads.teamsCacheClear()
    }

    // MARK: - JSON helpers

    /// Unsigned int from a JSON number (Rust `as_u64`: strings rejected).
    static func u64(_ v: Any?) -> UInt64? {
        if let n = v as? UInt64 { return n }
        if let n = v as? Int, n >= 0 { return UInt64(n) }
        return nil
    }

    private static func bodyData(_ resp: TokenHTTPResponse) -> Data {
        resp.data
    }
}

extension AuthEndpoints {
    /// Device-code `scope` param (matches `AuthConfig::work().scope` =
    /// AAD audience + `offline_access`, sent verbatim, not via grantScope).
    static let deviceCodeScope =
        "https://api.spaces.skype.com/.default offline_access"
}
