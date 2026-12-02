// Log.swift — NOLOAD: unified-log channels + friendly network errors.
//
// Read after the fact (zsh's builtin `log` shadows the tool; use the
// full path): /usr/bin/log show --last 30m --predicate
//   'subsystem == "dev.ostmac.OstMac" AND category == "network"'
//
// Subsystem = the bundle id; categories: network (one line per HTTP
// request from core: method, path template, status, ms), store (disk
// snapshot load/save durations) and launch (section time-to-content).
//
// Privacy: nothing user-identifying is ever interpolated. Path
// templates have every id-like segment replaced by `{id}` and the query
// dropped BEFORE they reach the logger, so they are logged `.public`;
// numbers (status, ms, counts) are public; free text (error strings
// from core carry URLs + response bodies) is `.private`. Tokens,
// message text, names and emails are never passed in at all.
import COstMac
import Foundation
import os

public enum Log {
    public static let subsystem = AppIdentity.bundleID
    public static let network = Logger(subsystem: subsystem, category: "network")
    public static let store = Logger(subsystem: subsystem, category: "store")
    public static let launch = Logger(subsystem: subsystem, category: "launch")
    /// §106 (SENDFIX): own-send lifecycle + open-chat delivery path
    /// (phase, route, ms, counts only — never text, names or ids).
    public static let send = Logger(subsystem: subsystem, category: "send")
    /// FIXPACK F2: pinned-message source outcomes (reason class only —
    /// never ids, names or message text).
    public static let pins = Logger(subsystem: subsystem, category: "pins")
    /// HWACCEL: one line per video codec session (hw, codec, path, size).
    public static let media = Logger(subsystem: subsystem, category: "media")

    /// Milliseconds since `start` (DispatchTime uptime).
    public static func ms(since start: UInt64) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000)
    }

    /// Route core's per-request observer (ost §77) into the network
    /// category. Idempotent (core keeps the first install).
    public static func installCoreObserver() {
        ostmac_set_request_log { method, url, status, ms in
            guard let method, let url else { return }
            Log.request(method: String(cString: method), url: String(cString: url),
                        status: Int(status), ms: Int(ms))
        }
    }

    /// Section time-to-content (launch category).
    public static func content(_ section: String, ms: Int, cached: Bool) {
        launch.info("content \(section, privacy: .public) \(ms, privacy: .public)ms source=\(cached ? "cache" : "network", privacy: .public)")
    }

    /// One HTTP request observed by core (network category). `url` is
    /// reduced to a redacted path template here — never logged raw.
    public static func request(method: String, url: String, status: Int, ms: Int) {
        let path = pathTemplate(url)
        if status >= 400 || status == 0 {
            network.error("\(method, privacy: .public) \(path, privacy: .public) status=\(status, privacy: .public) \(ms, privacy: .public)ms")
        } else {
            // Notice, not info: info lines are memory-only unless a fault
            // flushes them, so `log show` found nothing after the fact
            // (CHATTABS). Notice is persisted and shown by default.
            network.notice("\(method, privacy: .public) \(path, privacy: .public) status=\(status, privacy: .public) \(ms, privacy: .public)ms")
        }
    }

    /// Host + path with ids redacted, query/fragment dropped:
    /// `https://graph.microsoft.com/v1.0/teams/1a2b…/channels?x=1` →
    /// `graph.microsoft.com/v1.0/teams/{id}/channels`. Only known
    /// static route tokens survive (anything else — ids, names like
    /// `alice`, file names — becomes `{id}`), and only first-party
    /// service hosts survive (tenant hosts become `{host}`).
    public static func pathTemplate(_ url: String) -> String {
        var s = Substring(url)
        guard let r = s.range(of: "://") else { return "{url}" }
        s = s[r.upperBound...]
        if let q = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s = s[..<q] }
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        guard let host = parts.first, !host.isEmpty else { return "{url}" }
        // Everything after a drive path segment (`root:`, `items/<id>:`)
        // is user content (folder / file names).
        var tainted = false
        let rest = parts.dropFirst().map { seg -> String in
            if tainted { return "{id}" }
            if seg.hasSuffix(":") { tainted = true; return "{id}" }
            return isRouteToken(seg) ? String(seg) : "{id}"
        }
        return ([redactedHost(host)] + rest).joined(separator: "/")
    }

    /// First-party service hosts stay (route context); everything
    /// else — tenant hosts, regional leftovers, bare IPs — is `{host}`.
    /// The Graph host is single-sourced from the request helper base,
    /// never spelled here (the graph-allowlist lint forbids it).
    private static let graphHost: String =
        URL(string: TeamsAuthClient.graphBase)?.host?.lowercased() ?? ""

    /// Hostname out of a raw authority: strips userinfo (`user:pass@`)
    /// and any explicit port. The template must never echo credentials
    /// or ports, even when the remainder matches an allowlisted suffix.
    static func hostOnly(_ authority: Substring) -> String {
        var h = authority.lowercased()
        if let at = h.lastIndex(of: "@") { h = String(h[h.index(after: at)...]) }
        if h.hasPrefix("[") {
            if let end = h.firstIndex(of: "]") { h = String(h[...end]) }
        } else if let colon = h.firstIndex(of: ":") {
            h = String(h[..<colon])
        }
        return h
    }

    static func redactedHost(_ host: Substring) -> String {
        let h = hostOnly(host)
        if h == graphHost || h.hasSuffix(".teams.microsoft.com") {
            return h
        }
        return "{host}"
    }

    /// Static Graph/Teams/chat-service route words (compared
    /// case-insensitively). API versions (`v1.0`, `v2`) are covered by
    /// the version rule. Anything else is an id, name or user content.
    static let routeTokens: Set<String> = [
        "$value", "api", "buckets", "calendargroups", "calendars",
        "calendarview", "calls", "callrecords", "cancel", "channels",
        "chat", "chats", "children", "communications", "content",
        "contenttype", "conversations", "count", "csa", "delta", "drive",
        "driveitem", "driveitems", "events", "extensions", "getschedule",
        "groups", "joinedteams", "lists", "mail", "mailboxsettings",
        "mastercategories", "me", "meeting", "meetings", "members",
        "member", "messages", "notes", "onenote", "onlinemeetings",
        "outlook", "owners", "pages", "photo", "plans", "planner",
        "presence", "recordings", "root", "schedule", "search",
        "sections", "sendmail", "shares", "shared", "sites",
        "solutions", "subscriptions", "tab", "tabs", "tasks", "teams",
        "thumbnails", "transcripts", "users", "value", "virtualevents",
        "webinars",
    ]

    static func isRouteToken(_ seg: Substring) -> Bool {
        if seg.isEmpty { return true }
        // API versions (`v1.0`, `v2`) are the one digit-bearing route word.
        if seg.first == "v", seg.dropFirst().allSatisfy({ $0.isNumber || $0 == "." }), seg.count > 1 {
            return true
        }
        return routeTokens.contains(seg.lowercased())
    }

    /// Keep only a bounded service error code: letters, digits and
    /// `_. -`, truncated. Server-controlled text must never flow raw
    /// into logs, errors or diagnostics.
    public static func sanitizedCode(_ s: String, limit: Int = 64) -> String {
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        let kept = String(s.unicodeScalars.filter { allowed.contains($0) }.prefix(limit))
        return kept
    }

    /// Extract the service error code from a response body
    /// (`{"error": {"code": …}}`, `{"error": "…"}`, `{"code": …}`):
    /// code only, never the message, never the raw body.
    public static func errorCode(from data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ""
        }
        if let e = obj["error"] as? String { return sanitizedCode(e) }
        if let e = obj["error"] as? [String: Any], let c = e["code"] as? String {
            return sanitizedCode(c)
        }
        if let c = obj["code"] as? String { return sanitizedCode(c) }
        return ""
    }

    /// Scrub free-form transport/diagnostic text for errors that leave
    /// the module: strip URLs and emails, single line, bounded.
    public static func sanitizedError(_ s: String, limit: Int = 200) -> String {
        var text = s.replacingOccurrences(
            of: #"https?://[^\s]+"#, with: "{url}", options: .regularExpression)
        text = text.replacingOccurrences(
            of: #"[\w.+-]+@[\w-]+(\.[\w-]+)+"#, with: "{email}", options: .regularExpression)
        text = text.components(separatedBy: .newlines).joined(separator: " ")
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > limit {
            text = String(text.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return text
    }
}

/// User-facing wording for network failures (5xx, timeouts, offline,
/// throttling). Display-only: callers that branch on raw status text
/// keep the raw string; this maps it at the last step before the UI.
public enum FriendlyError {
    public static func message(_ raw: String) -> String {
        let s = raw.lowercased()
        if s.contains("timed out") || s.contains("timeout") || s.contains("deadline has elapsed") {
            return "Teams took too long to respond. Try again."
        }
        if s.contains("dns error") || s.contains("connection refused") || s.contains("network is unreachable")
            || s.contains("not connected to the internet") || s.contains("tcp connect error")
            || s.contains("error sending request") || s.contains("connection reset") {
            return "Can\u{2019}t reach Microsoft Teams. Check your connection."
        }
        if let code = httpStatus(in: raw) {
            if code == 429 { return "Teams is busy right now. Try again in a moment." }
            if (500...599).contains(code) {
                return "Teams is having trouble right now (\(code)). Try again in a moment."
            }
        }
        // Unknown input is never returned verbatim: raw core strings can
        // carry signed URLs, tokens or response bodies. Scrubbed text
        // keeps the safe remainder (pinned: plain strings pass through).
        return Log.sanitizedError(raw)
    }

    public static func message(for error: Error) -> String {
        if case CoreCallError.failed(let m) = error { return message(m) }
        return message(String(describing: error))
    }

    /// First `HTTP nnn` status in a core error string, if any.
    public static func httpStatus(in raw: String) -> Int? {
        guard let r = raw.range(of: "HTTP ") else { return nil }
        let digits = raw[r.upperBound...].prefix(3)
        guard digits.count == 3, digits.allSatisfy(\.isNumber) else { return nil }
        return Int(digits)
    }
}
