// TokenRefresh.swift — R13 token-store lane: Swift refresh flow.
//
// Port of `ost::auth::oauth::refresh_for` + `exchange_skype_token` (work
// path only; personal stays unimplemented in both — documented gap, not a
// regression). Same client_id/tenant/scopes/endpoints, same rotation and
// best-effort derived fan-out rules. The fetcher is injected so tests never
// touch the network. Auth-critical: never log token values.
import Foundation

// MARK: - Endpoint table (single source; test pins the Rust literals)

/// All auth URLs/scopes in one table. Values must equal the Rust literals
/// (`AuthConfig::work`, `build_client`, `acquire_*`, `AUTHZ_URL_WORK`) —
/// pinned by `TokenRefreshTests.testEndpointsMatchRust`.
public enum AuthEndpoints {
    public static let clientID = "1fec8e78-bce4-4aaf-ab1b-5451cc387264"
    public static let tenant = "common"
    public static let tokenURL =
        "https://login.microsoftonline.com/common/oauth2/v2.0/token"
    public static let deviceCodeURL =
        "https://login.microsoftonline.com/common/oauth2/v2.0/devicecode"
    public static let authorizeURL =
        "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"
    public static let authzWorkURL =
        "https://teams.microsoft.com/api/authsvc/v1.0/authz"
    public static let scopeAAD = "https://api.spaces.skype.com/.default"
    public static let scopeGraph = "https://graph.microsoft.com/.default"
    public static let scopeIC3 = "https://ic3.teams.office.com/.default"
    public static let scopeRecorder =
        "4580fd1d-e5a3-4f56-9ad1-aab0e3bf8f76/.default"

    /// RT-grant scope param: `<aud>/.default` + `offline_access` (matches
    /// the oauth2 `add_scope` pair in Rust).
    public static func grantScope(_ audience: String) -> String {
        "\(audience) offline_access"
    }
}

// MARK: - Fetcher seam

public struct TokenHTTPResponse: Sendable {
    public let status: Int
    public let data: Data

    public init(status: Int, data: Data) {
        self.status = status
        self.data = data
    }
}

public protocol TokenRefreshFetcher: Sendable {
    func post(url: URL, headers: [String: String], body: Data) async throws
        -> TokenHTTPResponse
}

public enum TokenRefreshError: Error, Sendable, Equatable {
    case network(String)
    case tokenRejected(String)
    case persist(String)
    /// The credential generation moved during the grants (logout cleared the
    /// refresh token, or a newer login/refresh rotated it). Saving this
    /// stale transaction would resurrect the logout or clobber the newer
    /// login, so the refresh aborts without writing (P2-B04).
    case superseded(String)
}

/// URLSession-backed fetcher for production use. Own ephemeral session
/// (never .shared): grant bodies carry refresh tokens, so no ambient
/// cookies or credential storage may ride along, and no cross-origin
/// redirect is ever followed (P2-B02).
public struct URLSessionTokenFetcher: TokenRefreshFetcher {
    // One reused transport, not one per refresh: grant POSTs share the
    // ephemeral, redirect-locked session.
    private static let sharedSession = URLSession(
        configuration: CredentialedSession.configuration(),
        delegate: CredentialedRedirectDelegate(grantsOnly: true),
        delegateQueue: nil)

    /// The reused transport (tests inject stub fetchers instead).
    public static let shared = URLSessionTokenFetcher(session: sharedSession)

    private let session: URLSession

    public init(session: URLSession? = nil) {
        self.session = session ?? Self.sharedSession
    }

    public func post(url: URL, headers: [String: String], body: Data) async throws
        -> TokenHTTPResponse
    {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let request = req
        let session = self.session
        do {
            let (data, resp) = try await session.data(for: request)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return TokenHTTPResponse(status: status, data: data)
        } catch {
            throw TokenRefreshError.network(String(describing: error))
        }
    }
}

// MARK: - Refresh flow (mirrors `oauth::refresh_for`)

public enum TokenRefresh {
    /// Refresh one profile. Returns false (zero network calls) when no
    /// refresh token is stored. Throws when the AAD grant fails or the
    /// write-through save fails; derived (skype/graph/ic3/recorder)
    /// failures are best-effort (kept going, never fail the refresh).
    public static func refresh(
        profile: String,
        store: any TokenStore,
        fetcher: any TokenRefreshFetcher,
        now: @Sendable @escaping () -> UInt64 = { TokenStatus.nowSecs() }
    ) async throws -> Bool {
        let name = TomlConfig.normalize(profile)
        var slots = store.load(profile: name)
        guard let rt = slots.refreshToken, !CredentialText.isBlank(rt) else {
            return false
        }

        // 1. AAD grant (rotation persisted PROMPTLY, before the fan-out).
        // Failure is loud. A crash between the AAD grant and the derived
        // calls must not lose the server-rotated RT: the consumed one
        // may already be invalid, so the rotation commits (generation-
        // checked) before any further network happens.
        let aad = try await grant(
            audience: AuthEndpoints.scopeAAD, refreshToken: rt, fetcher: fetcher
        )
        slots.accessToken = StoredTokenValue(
            token: aad.accessToken, now: now(), expiresIn: aad.expiresIn
        )
        var liveRT = rt
        if let rotated = aad.refreshToken, !CredentialText.isBlank(rotated) {
            slots.refreshToken = rotated
            liveRT = rotated
        }
        try await persistChecked(
            store: store, profile: name, slots: slots, baselineRT: rt
        )
        // The rotation above is committed: the chain baseline for the
        // final commit is what the store holds now.
        let savedRT = slots.refreshToken

        // 2. Skype exchange via authsvc (best-effort).
        if let skype = try? await exchangeSkype(
            aadToken: aad.accessToken, fetcher: fetcher
        ) {
            slots.skypeToken = StoredTokenValue(
                token: skype.token, now: now(), expiresIn: skype.expiresIn
            )
            if let gtms = skype.regionGtms {
                slots.regionGtms = gtms
            }
        }

        // 3. Derived fan-out (each best-effort, never fails the refresh).
        // Derived rotations are adopted, not ignored: the newest RT the
        // server issued chains every later grant and the final commit.
        if !CredentialText.isBlank(liveRT) {
            if let g = try? await grant(
                audience: AuthEndpoints.scopeGraph, refreshToken: liveRT,
                fetcher: fetcher
            ) {
                slots.graphToken = StoredTokenValue(
                    token: g.accessToken, now: now(), expiresIn: g.expiresIn
                )
                if let rotated = g.refreshToken,
                   !CredentialText.isBlank(rotated)
                {
                    slots.refreshToken = rotated
                    liveRT = rotated
                }
            }
            if let ic3 = try? await grant(
                audience: AuthEndpoints.scopeIC3, refreshToken: liveRT,
                fetcher: fetcher
            ) {
                slots.ic3Token = StoredTokenValue(
                    token: ic3.accessToken, now: now(), expiresIn: ic3.expiresIn
                )
                if let rotated = ic3.refreshToken,
                   !CredentialText.isBlank(rotated)
                {
                    slots.refreshToken = rotated
                    liveRT = rotated
                }
            }
            if let rec = try? await grant(
                audience: AuthEndpoints.scopeRecorder, refreshToken: liveRT,
                fetcher: fetcher
            ) {
                slots.recorderToken = StoredTokenValue(
                    token: rec.accessToken, now: now(), expiresIn: rec.expiresIn
                )
                if let rotated = rec.refreshToken,
                   !CredentialText.isBlank(rotated)
                {
                    slots.refreshToken = rotated
                    liveRT = rotated
                }
            }
        }

        // 4. Compare-and-commit on the credential generation (P2-B04):
        // the chain we extended must still be the stored one. A logout
        // cleared it, or a newer login/refresh rotated past our prompt
        // save — saving this stale transaction would resurrect the
        // logout or clobber the newer login. A superseded refresh never
        // writes, never clears, and never reports success. Write-through
        // is part of success (STAY-36 ride the TOML).
        try await persistChecked(
            store: store, profile: name, slots: slots, baselineRT: savedRT
        )
        return true
    }

    /// Generation-checked write: the stored refresh token must still be
    /// the one this transaction consumed. Throws `.superseded` (logout
    /// or a newer login/refresh won the race) or `.persist`.
    private static func persistChecked(
        store: any TokenStore, profile: String, slots: TokenSlots,
        baselineRT: String?
    ) async throws {
        let current = store.load(profile: profile)
        guard current.refreshToken == baselineRT else {
            throw TokenRefreshError.superseded(
                "refresh superseded by logout or newer login"
            )
        }
        do {
            try store.save(slots, profile: profile)
        } catch {
            throw TokenRefreshError.persist(String(describing: error))
        }
    }

    /// Login-path backfill rule (matches `oauth::login` lines 210-221):
    /// valid AAD + missing ic3/recorder + RT present → refresh to acquire
    /// the missing derived tokens.
    public static func loginNeedsRefresh(_ slots: TokenSlots, now: UInt64) -> Bool {
        guard let aad = slots.accessToken, !aad.isExpired(now: now) else {
            return false
        }
        guard slots.refreshToken != nil else { return false }
        return slots.recorderToken == nil || slots.ic3Token == nil
    }

    // MARK: - Grants

    struct Grant: Sendable {
        let accessToken: String
        let expiresIn: UInt64?
        let refreshToken: String?
    }

    struct SkypeExchange: Sendable {
        let token: String
        let expiresIn: UInt64?
        let regionGtms: String?
    }

    static func grant(
        audience: String,
        refreshToken: String,
        fetcher: any TokenRefreshFetcher
    ) async throws -> Grant {
        guard let url = URL(string: AuthEndpoints.tokenURL) else {
            throw TokenRefreshError.network("bad token URL")
        }
        // Strict form encoding (DeviceAuth.formEncode): URL query
        // builders are NOT form encoders — a literal `+` in a token must
        // survive as `%2B`, never decode server-side as a space.
        let body = DeviceAuth.formEncode([
            ("grant_type", "refresh_token"),
            ("client_id", AuthEndpoints.clientID),
            ("refresh_token", refreshToken),
            ("scope", AuthEndpoints.grantScope(audience)),
        ])
        let resp: TokenHTTPResponse
        do {
            resp = try await fetcher.post(
                url: url,
                headers: [
                    "Content-Type": "application/x-www-form-urlencoded",
                ],
                body: body
            )
        } catch let e as TokenRefreshError {
            throw e
        } catch {
            throw TokenRefreshError.network(String(describing: error))
        }
        guard (200 ... 299).contains(resp.status) else {
            throw TokenRefreshError.tokenRejected(
                "token grant HTTP \(resp.status)"
            )
        }
        return try parseGrant(resp.data)
    }

    static func parseGrant(_ data: Data) throws -> Grant {
        guard let obj = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any],
            let access = obj["access_token"] as? String, !access.isEmpty
        else {
            throw TokenRefreshError.tokenRejected("grant missing access_token")
        }
        var expires: UInt64?
        if let n = obj["expires_in"] as? Int, n >= 0 {
            expires = UInt64(n)
        } else if let n = obj["expires_in"] as? UInt64 {
            expires = n
        } else if let s = obj["expires_in"] as? String, let n = UInt64(s) {
            expires = n
        }
        let rotated = (obj["refresh_token"] as? String).flatMap {
            $0.isEmpty ? nil : $0
        }
        return Grant(
            accessToken: access, expiresIn: expires, refreshToken: rotated
        )
    }

    /// Work-path Skype exchange (matches `exchange_skype_token(work)`:
    /// Bearer [REDACTED] AAD, Content-Length 0, `tokens.skypeToken` required,
    /// `regionGtms` optional).
    static func exchangeSkype(
        aadToken: String, fetcher: any TokenRefreshFetcher
    ) async throws -> SkypeExchange {
        guard let url = URL(string: AuthEndpoints.authzWorkURL) else {
            throw TokenRefreshError.network("bad authz URL")
        }
        let resp: TokenHTTPResponse
        do {
            resp = try await fetcher.post(
                url: url,
                headers: [
                    "Authorization": "Bearer \(aadToken)",
                    "Content-Length": "0",
                ],
                body: Data()
            )
        } catch let e as TokenRefreshError {
            throw e
        } catch {
            throw TokenRefreshError.network(String(describing: error))
        }
        guard (200 ... 299).contains(resp.status) else {
            throw TokenRefreshError.tokenRejected(
                "authsvc HTTP \(resp.status)"
            )
        }
        guard let obj = try? JSONSerialization.jsonObject(with: resp.data)
            as? [String: Any],
            let tokens = obj["tokens"] as? [String: Any],
            let skype = tokens["skypeToken"] as? String, !skype.isEmpty
        else {
            throw TokenRefreshError.tokenRejected(
                "authsvc response missing skypeToken"
            )
        }
        var expires: UInt64?
        if let n = tokens["expiresIn"] as? Int, n >= 0 {
            expires = UInt64(n)
        } else if let n = tokens["expiresIn"] as? UInt64 {
            expires = n
        }
        var gtms: String?
        if let g = obj["regionGtms"], !(g is NSNull),
           let gdata = try? JSONSerialization.data(
               withJSONObject: g, options: [.sortedKeys]
           ),
           let gstr = String(data: gdata, encoding: .utf8)
        {
            // serde_json parity: it never emits `\/` for slashes.
            gtms = gstr.replacingOccurrences(of: "\\/", with: "/")
        }
        return SkypeExchange(
            token: skype, expiresIn: expires, regionGtms: gtms
        )
    }
}

// MARK: - Singleflight (one in-flight refresh per profile)

/// Coalesces overlapping refreshes for the same profile into one network
/// flow (RT-rotation race guard: the second caller joins the first task
/// instead of firing a second grant with a stale RT).
public actor RefreshSingleflight {
    /// Process-wide coordinator: every credential writer that does not
    /// carry its own instance funnels through here, so two stacks
    /// (sync `ensureFresh`, `TeamsAuthClient.build`, UI-triggered
    /// refreshes) never fire competing grants with the same RT.
    public static let shared = RefreshSingleflight()

    private var inflight: [String: Task<Bool, Error>] = [:]

    public init() {}

    public func refresh(
        profile: String,
        store: any TokenStore,
        fetcher: any TokenRefreshFetcher,
        now: @Sendable @escaping () -> UInt64 = { TokenStatus.nowSecs() }
    ) async throws -> Bool {
        let name = TomlConfig.normalize(profile)
        if let pending = inflight[name] {
            return try await pending.value
        }
        let task = Task<Bool, Error> {
            try await TokenRefresh.refresh(
                profile: name, store: store, fetcher: fetcher, now: now
            )
        }
        inflight[name] = task
        do {
            let ok = try await task.value
            inflight[name] = nil
            return ok
        } catch {
            inflight[name] = nil
            throw error
        }
    }
}
