// CredentialedOrigin.swift — S1: authenticate the destination before
// attaching credentials.
//
// Every helper that attaches a token (TeamsAuthClient graph/teams/csa/
// chat helpers, ReadSync.livePut, meeting-options + messaging-policy
// readers) routes its URL through this gate: HTTPS only, no userinfo,
// no explicit port, and a service/audience-specific host allowlist.
// Absolute-string APIs can no longer smuggle an attacker's origin in,
// and dynamic (server-provided region) bases are re-checked at every
// send, not trusted on receipt.
//
// Redirects are revalidated in `CredentialedRedirectDelegate`: a
// redirect to an unsafe target is cancelled, and credential headers
// (Authorization, Authentication, X-SkypeToken, plus any custom header
// the caller marked credentialed by name) never cross origins.
// Preauthenticated uploads (driveSessionPut) stay bearer-free; they get
// transport validation only (HTTPS, no userinfo/port) with no host
// allowlist, since upload hosts are server-issued per session.
import Foundation

/// Ephemeral, cookie-free, credential-store-free session configuration
/// for every token-bearing URLSession (P2-B02). The default configuration
/// inherits the shared cookie jar and URL credential storage, so a
/// redirect (or a related-domain response) could widen ambient credentials;
/// token and upload sessions must carry nothing but their explicit headers.
public enum CredentialedSession {
    /// Bounded request deadline (60 s): reads never hang past it, and
    /// the sync bridges layer their own timeout on top. The resource
    /// deadline stays at the system default: a large single-shot upload
    /// may legitimately run longer than any fixed cap.
    public static let requestTimeout: TimeInterval = 60

    public static func configuration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.timeoutIntervalForRequest = requestTimeout
        return cfg
    }
}

/// Which credential audience a URL carries a token for. Each case maps
/// to the hosts that audience is valid on.
public enum CredentialedService: Sendable, Hashable {
    /// Graph Bearer [REDACTED] `graph.microsoft.com` only.
    case graph
    /// X-SkypeToken Teams endpoints.
    case teams
    /// Bearer [REDACTED] + client version (CSA endpoint family).
    case csa
    /// `Authentication: skypetoken=` native chat endpoints.
    case chat
    /// Chat-service property writes (livePut, meeting-chat alerts).
    case chatService
    /// Middle-tier meeting-options / messaging-policy endpoints.
    case middleTier
}

public enum CredentialedOrigin {
    /// Teams-service suffixes, mirroring `ReadCore.isChatPageLink` plus
    /// the `msg.` chat-host shape of `defaultChatService`. Regional
    /// (`amer`/`emea`/…) hosts arrive as subdomains, never new roots.
    public static let teamsServiceSuffixes = [
        "teams.microsoft.com",
        "msg.teams.microsoft.com",
        "teams.microsoft.us",
        "msg.teams.microsoft.us",
    ]

    /// The only host a Graph token is ever valid on, derived from the
    /// same constant the graph helpers build on (the lint owns the
    /// literal there; this file never re-spells it — unparseable falls
    /// back to "", which matches no origin: fail closed).
    public static var graphHost: String {
        URL(string: TeamsAuthClient.graphBase)?.host?.lowercased() ?? ""
    }

    /// Transport rule for every credentialed or preauthenticated URL:
    /// HTTPS, no userinfo, no explicit port. Nil when violated.
    public static func validatedTransport(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "https" else { return nil }
        guard url.user == nil, url.password == nil else { return nil }
        guard url.port == nil else { return nil }
        guard let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Full gate: transport rule + service host allowlist. Throws
    /// `TeamsAuthError.network` naming the offending origin (never the
    /// token).
    public static func validated(
        _ url: URL, for service: CredentialedService
    ) throws -> URL {
        guard validatedTransport(url) != nil else {
            throw TeamsAuthError.network(
                "refusing credentialed request: unsafe transport for "
                    + (url.host ?? "?"))
        }
        let host = (url.host ?? "").lowercased()
        let ok: Bool
        switch service {
        case .graph:
            ok = host == graphHost
        case .teams, .csa, .chat, .chatService, .middleTier:
            ok = teamsServiceSuffixes.contains {
                host == $0 || host.hasSuffix("." + $0)
            }
        }
        guard ok else {
            throw TeamsAuthError.network(
                "refusing credentialed request: origin not allowed for "
                    + "this credential: " + host)
        }
        return url
    }

    /// String entry point: parse, then gate. Unparseable and
    /// disallowed origins both throw (no credential is attached).
    public static func validated(
        _ string: String, for service: CredentialedService
    ) throws -> URL {
        guard let url = URL(string: string) else {
            throw TeamsAuthError.network("bad URL")
        }
        return try validated(url, for: service)
    }

    /// Transport-only check for bearer-free preauthenticated URLs
    /// (drive upload sessions): HTTPS + no userinfo/port, any host.
    public static func validatedTransport(_ string: String) throws -> URL {
        guard let url = URL(string: string), validatedTransport(url) != nil
        else {
            throw TeamsAuthError.network(
                "refusing upload request: unsafe transport")
        }
        return url
    }

    /// One path segment (chat id, tenant/organizer/thread/message id):
    /// never empty, never carries `/ ? # \` (no breakout into a new
    /// path, query or fragment), never a dot segment (`.` / `..` survive
    /// encoding and normalize away at the server), percent-encoded
    /// otherwise so ids with `: @` (chat ids) survive untouched and
    /// anything else is inert.
    public static func pathSegment(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        guard s != ".", s != ".." else { return nil }
        guard s.rangeOfCharacter(from: CharacterSet(charactersIn: "/?#\\")) == nil
        else { return nil }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~:@!$&'()*+,;=")
        return s.addingPercentEncoding(withAllowedCharacters: allowed)
    }
}

/// Redirect revalidation for the URLSession-backed transports. Pure
/// decision functions (unit-tested); the delegate below applies them.
///
/// `forwardedHeaders` is the S1 strip primitive (same-origin: everything;
/// cross-origin: everything except the fixed credential list). P2-B02
/// narrows it: that primitive protects a header *list*, not the request —
/// a cross-origin redirect still carried the method, the body and every
/// non-listed header. `policyDecision` is the gate every credentialed
/// session now uses: grants and authenticated writes never follow a
/// cross-origin redirect; reads follow one only to an explicit
/// service-valid target, on a fresh credential-free request.
public enum CredentialedRedirect {
    /// Header names treated as credentials (case-insensitive). Covers
    /// the client's own schemes plus Cookie: session cookies are
    /// origin-bound by the store, but a redirect must never widen them.
    public static let credentialHeaders: Set<String> = [
        "authorization",
        "authentication",
        "x-skypetoken",
        "proxy-authorization",
        "cookie",
    ]

    public static func isSameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.scheme?.lowercased() == b.scheme?.lowercased()
            && (a.host ?? "").lowercased() == (b.host ?? "").lowercased()
            && a.port == b.port
    }

    /// Headers to forward to the redirect target, or nil to cancel the
    /// redirect (target fails transport validation). Same-origin:
    /// everything. Cross-origin: everything except credentials.
    public static func forwardedHeaders(
        from: URL, to: URL, headers: [String: String]
    ) -> [String: String]? {
        forwardedHeaders(
            from: from, to: to, headers: headers,
            additionalCredentialHeaders: [])
    }

    /// Strip primitive with a caller-credential-header API (P2-B02): names
    /// beyond `credentialHeaders` that the caller treats as credentials
    /// (e.g. a per-integration secret header) are stripped cross-origin too.
    /// Comparison is case-insensitive; unlisted headers still forward, so
    /// callers must route this through `policyDecision`, which additionally
    /// restricts the target and the request shape.
    public static func forwardedHeaders(
        from: URL, to: URL, headers: [String: String],
        additionalCredentialHeaders: Set<String>
    ) -> [String: String]? {
        guard CredentialedOrigin.validatedTransport(to) != nil else {
            return nil
        }
        guard !isSameOrigin(from, to) else { return headers }
        let extra = Set(additionalCredentialHeaders.map { $0.lowercased() })
        return headers.filter {
            let name = $0.key.lowercased()
            return !credentialHeaders.contains(name) && !extra.contains(name)
        }
    }

    /// Read methods: redirects may preserve the request. Anything else is
    /// an authenticated write (or a token grant body): only same-origin.
    public static func isReadMethod(_ method: String) -> Bool {
        method.uppercased() == "GET" || method.uppercased() == "HEAD"
    }

    /// P2-B02 redirect gate. Returns the headers for a FRESH request to
    /// `to` (no body, no ambient state — the delegate builds it), or nil
    /// to cancel the redirect:
    /// - unsafe target transport (cleartext, userinfo, port) → cancel;
    /// - same-origin → everything (the request never leaves its origin);
    /// - token-grant sessions (`grantsOnly`) or authenticated writes
    ///   (non-read method) crossing origins → cancel by default;
    /// - cross-origin reads → follow only to a target valid for one of the
    ///   session's `services` (explicit service-specific read redirect),
    ///   with credential headers (fixed list plus the caller's) stripped.
    public static func policyDecision(
        from: URL, to: URL, method: String, headers: [String: String],
        services: [CredentialedService], grantsOnly: Bool,
        additionalCredentialHeaders: Set<String> = []
    ) -> [String: String]? {
        guard CredentialedOrigin.validatedTransport(to) != nil else {
            return nil
        }
        guard !isSameOrigin(from, to) else { return headers }
        if grantsOnly || !isReadMethod(method) {
            return nil
        }
        guard
            services.contains(where: {
                (try? CredentialedOrigin.validated(to, for: $0)) != nil
            })
        else {
            return nil
        }
        return forwardedHeaders(
            from: from, to: to, headers: headers,
            additionalCredentialHeaders: additionalCredentialHeaders)
    }
}

/// URLSession delegate enforcing `CredentialedRedirect` on every
/// redirect for the credentialed transports. Retained by the session
/// that installs it.
///
/// `services` is the explicit service-specific redirect allowlist for
/// cross-origin *reads* on this session (P2-B02); grants (`grantsOnly`)
/// and authenticated writes never follow cross-origin. Defaults fail
/// closed: an empty allowlist cancels every cross-origin redirect.
final class CredentialedRedirectDelegate: NSObject, URLSessionTaskDelegate,
    @unchecked Sendable
{
    let services: [CredentialedService]
    let grantsOnly: Bool
    let additionalCredentialHeaders: Set<String>

    init(
        services: [CredentialedService] = [],
        grantsOnly: Bool = false,
        additionalCredentialHeaders: Set<String> = []
    ) {
        self.services = services
        self.grantsOnly = grantsOnly
        self.additionalCredentialHeaders = additionalCredentialHeaders
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let fromURL = task.currentRequest?.url,
              let toURL = request.url
        else {
            completionHandler(nil)
            return
        }
        let method = request.httpMethod ?? "GET"
        let headers = request.allHTTPHeaderFields ?? [:]
        guard let forwarded = CredentialedRedirect.policyDecision(
            from: fromURL, to: toURL, method: method, headers: headers,
            services: services, grantsOnly: grantsOnly,
            additionalCredentialHeaders: additionalCredentialHeaders
        ) else {
            completionHandler(nil)
            return
        }
        if CredentialedRedirect.isSameOrigin(fromURL, toURL) {
            completionHandler(request)
            return
        }
        // Fresh credential-free request: the stripped headers on a new
        // request — no body, no ambient session state rides a redirect to
        // another origin (P2-B02).
        var fresh = URLRequest(url: toURL)
        fresh.httpMethod = method
        for (key, value) in forwarded {
            fresh.setValue(value, forHTTPHeaderField: key)
        }
        completionHandler(fresh)
    }
}
