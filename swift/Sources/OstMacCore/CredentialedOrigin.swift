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

/// Which credential audience a URL carries a token for. Each case maps
/// to the hosts that audience is valid on.
public enum CredentialedService: Sendable {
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
    /// path, query or fragment), percent-encoded otherwise so ids with
    /// `: @` (chat ids) survive untouched and anything else is inert.
    public static func pathSegment(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        guard s.rangeOfCharacter(from: CharacterSet(charactersIn: "/?#\\")) == nil
        else { return nil }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~:@!$&'()*+,;=")
        return s.addingPercentEncoding(withAllowedCharacters: allowed)
    }
}

/// Redirect revalidation for the URLSession-backed transports. Pure
/// decision function (unit-tested); the delegate below applies it.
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
        guard CredentialedOrigin.validatedTransport(to) != nil else {
            return nil
        }
        guard !isSameOrigin(from, to) else { return headers }
        return headers.filter {
            !credentialHeaders.contains($0.key.lowercased())
        }
    }
}

/// URLSession delegate enforcing `CredentialedRedirect` on every
/// redirect for the credentialed transports. Retained by the session
/// that installs it.
final class CredentialedRedirectDelegate: NSObject, URLSessionTaskDelegate,
    @unchecked Sendable
{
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
        let headers = request.allHTTPHeaderFields ?? [:]
        guard let forwarded = CredentialedRedirect.forwardedHeaders(
            from: fromURL, to: toURL, headers: headers
        ) else {
            completionHandler(nil)
            return
        }
        var redirected = request
        for key in headers.keys where forwarded[key] == nil {
            redirected.setValue(nil, forHTTPHeaderField: key)
        }
        for (key, value) in forwarded {
            redirected.setValue(value, forHTTPHeaderField: key)
        }
        completionHandler(redirected)
    }
}
