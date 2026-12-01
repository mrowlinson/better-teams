// TeamsJSPolicy.swift — pure rules of the native TeamsJS host (APPHOST
// phase 1): app context, manifest URL placeholders, the validDomains
// navigation allowlist, which resource getAuthToken may mint for, and
// the Teams theme name. Unit-tested; no WebKit, no I/O.
import AppKit
import Foundation

public enum TeamsJSTransport: String, Sendable, Codable {
    /// The app page is the top document; a document-start shim defines
    /// `window.nativeInterface.framelessPostMessage` (TeamsJS picks it
    /// when it has no parent/opener).
    case frameless
    /// A host page at the https://teams.microsoft.com origin embeds the
    /// app and relays postMessage (for apps that insist on a parent).
    case iframe
}

/// What the host tells the app about itself and the user (legacy
/// `getContext` shape; TeamsJS v2 maps it to `app.Context`).
public struct TeamsJSAppContext: Sendable, Equatable {
    public var appId = ""
    public var entityId = ""
    public var subEntityId = ""
    public var frameContext = "content"
    public var hostClientType = "desktop"
    public var hostName = "Teams"
    public var locale = "en-us"
    public var theme = "default"
    public var tenantId = ""
    public var userObjectId = ""
    public var userPrincipalName = ""
    public var userDisplayName = ""
    public var teamId: String?
    public var channelId: String?
    public var groupId: String?
    public var teamName: String?
    public var channelName: String?
    /// SharePoint values (APPHOST-B3): tenant or team site, OneDrive.
    public var teamSiteUrl = ""
    public var teamSiteDomain = ""
    public var teamSitePath = ""
    public var mySiteDomain = ""
    public var mySitePath = ""
    public var sessionId = UUID().uuidString.lowercased()
    public var appSessionId = UUID().uuidString.lowercased()
    public init() {}
}

public enum TeamsJSPolicy {
    // MARK: context values

    /// Teams theme name for an appearance: `default` / `dark` / `contrast`.
    public static func theme(dark: Bool, increaseContrast: Bool) -> String {
        increaseContrast ? "contrast" : (dark ? "dark" : "default")
    }

    @MainActor
    public static func theme(for appearance: NSAppearance) -> String {
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return theme(dark: dark, increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }

    /// BCP-47, lowercased as Teams sends it (`en-us`, `de-de`).
    public static func locale(_ l: Locale = .current) -> String {
        let lang = l.language.languageCode?.identifier ?? "en"
        guard let region = l.region?.identifier else { return lang.lowercased() }
        return "\(lang)-\(region)".lowercased()
    }

    // MARK: manifest URL placeholders

    /// Placeholders filled from SharePoint (the host looks them up).
    static let siteKeys: Set<String> = ["teamsiteurl", "teamsitedomain", "teamsitepath", "mysitedomain", "mysitepath",
                                        "sharepointsite.teamsiteurl", "sharepointsite.teamsitedomain",
                                        "sharepointsite.teamsitepath", "sharepointsite.mysitedomain",
                                        "sharepointsite.mysitepath", "sharepointdomains"]

    /// Fills the documented tab placeholders (`{locale}`, `{tid}`,
    /// `{entityId}`, `{userObjectId}`, `{upn}`, `{theme}`, `{teamName}`,
    /// `{teamSiteDomain}`…) in one forward pass. Values are
    /// percent-encoded, except site values before the query (they are
    /// the URL's host/path); unknown placeholders become "". A `{` with
    /// no closing `}` is kept verbatim, and so is a brace that is not a
    /// placeholder name (OneDrive's query carries a JSON literal).
    /// TeamsJS v2 dotted names (`{user.id}`, `{app.host.name}`…) map to
    /// the same values. `encode: false` = raw values (manifest domains
    /// and resources).
    public static func expand(_ template: String, _ c: TeamsJSAppContext, encode: Bool = true) -> String {
        let values = placeholderValues(c)
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#?/")
        var out = ""
        // Zero-width spaces inside a manifest (Visio) would hide a key.
        var rest = Substring(template.replacingOccurrences(of: "\u{200B}", with: ""))
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            out += rest[..<open]
            let name = rest[rest.index(after: open)..<close]
            guard isPlaceholderName(name) else {
                out += "{"
                rest = rest[rest.index(after: open)...]
                continue
            }
            let key = name.lowercased()
            let v = values[key] ?? ""
            if !encode {
                out += v
            } else if siteKeys.contains(key), !out.contains("?") {
                out += v.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
            } else {
                out += v.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            }
            rest = rest[rest.index(after: close)...]
        }
        return out + rest
    }

    /// `{name}` with letters, digits, `.` or `_` only.
    static func isPlaceholderName(_ s: Substring) -> Bool {
        !s.isEmpty && s.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "." || $0 == "_" }
    }

    /// The Teams web origin apps may be told they are hosted by
    /// (`{sourceOrigin}`: Office and SharePoint post back to it).
    public static let hostOrigin = "https://teams.microsoft.com"

    /// Lowercased placeholder name → value, v1 and v2 (dotted) names.
    static func placeholderValues(_ c: TeamsJSAppContext) -> [String: String] {
        let v1: [String: String] = [
            "locale": c.locale, "theme": c.theme, "tid": c.tenantId, "entityid": c.entityId,
            "subentityid": c.subEntityId, "sessionid": c.sessionId, "appsessionid": c.appSessionId,
            "hostclienttype": c.hostClientType, "ringid": "general", "userprincipalname": c.userPrincipalName,
            "loginhint": c.userPrincipalName, "upn": c.userPrincipalName, "userobjectid": c.userObjectId,
            "groupid": c.groupId ?? "", "channelid": c.channelId ?? "", "teamid": c.teamId ?? "",
            "frameContext".lowercased(): c.frameContext, "hostname": c.hostName,
            "teamname": c.teamName ?? "", "channelname": c.channelName ?? "",
            "channeltype": c.channelId == nil ? "" : "Regular",
            "teamsiteurl": c.teamSiteUrl, "teamsitedomain": c.teamSiteDomain, "teamsitepath": c.teamSitePath,
            "mysitedomain": c.mySiteDomain, "mysitepath": c.mySitePath,
            "sourceorigin": hostOrigin, "tenantsku": "enterprise", "userlicensetype": "Unknown",
        ]
        // TeamsJS v2 context names (app.Context) for the same values.
        let v2: [String: String] = [
            "user.id": c.userObjectId, "user.tenant.id": c.tenantId, "user.loginhint": c.userPrincipalName,
            "user.userprincipalname": c.userPrincipalName, "user.displayname": c.userDisplayName,
            "app.locale": c.locale, "app.theme": c.theme, "app.sessionid": c.appSessionId,
            "app.host.name": c.hostName, "app.host.clienttype": c.hostClientType, "app.host.ringid": "general",
            "app.host.sessionid": c.sessionId, "page.id": c.entityId, "page.subpageid": c.subEntityId,
            "page.framecontext": c.frameContext, "page.renderingsurface": "",
            "team.internalid": c.teamId ?? "", "team.groupid": c.groupId ?? "", "team.displayname": c.teamName ?? "",
            "channel.id": c.channelId ?? "", "channel.displayname": c.channelName ?? "",
            "sharepointsite.teamsiteurl": c.teamSiteUrl, "sharepointsite.teamsitedomain": c.teamSiteDomain,
            "sharepointsite.teamsitepath": c.teamSitePath, "sharepointsite.mysitedomain": c.mySiteDomain,
            "sharepointsite.mysitepath": c.mySitePath,
        ]
        return v1.merging(v2) { a, _ in a }
    }

    /// Whether a launch uses SharePoint placeholders (the host must look
    /// the site values up before loading it).
    public static func needsSite(_ l: TeamsAppLaunch) -> Bool {
        ([l.contentTemplate, l.resource ?? ""] + l.validDomains).contains { s in
            let low = s.lowercased()
            return siteKeys.contains { low.contains("{\($0)}") }
        }
    }

    /// `l` with placeholders filled in its token resource and
    /// validDomains (raw values; `https://{teamSiteDomain}` → the tenant).
    public static func resolved(_ l: TeamsAppLaunch, _ c: TeamsJSAppContext) -> TeamsAppLaunch {
        var r = l
        r.resource = l.resource.map { expand($0, c, encode: false) }
        r.validDomains = l.validDomains.flatMap { d -> [String] in
            // `{sharePointDomains}`: the tenant's SharePoint hosts.
            if d.lowercased().contains("{sharepointdomains}") { return [c.teamSiteDomain, c.mySiteDomain] }
            return [expand(d, c, encode: false)]
        }.filter { !$0.isEmpty }
        return r
    }

    /// Host of a site URL, and its path (no trailing slash):
    /// `https://contoso.sharepoint.com/sites/X/` → (`contoso…`, `/sites/X`).
    public static func siteParts(_ url: String?) -> (domain: String, path: String) {
        guard let url, let u = URL(string: url), let h = u.host else { return ("", "") }
        var path = u.path
        while path.hasSuffix("/") { path.removeLast() }
        return (h.lowercased(), path)
    }

    /// OneDrive `webUrl` (`…/personal/<user>/Documents`) → its site path.
    public static func mySitePath(_ url: String?) -> String {
        let path = siteParts(url).path
        let parts = path.split(separator: "/")
        guard let i = parts.firstIndex(of: "personal"), i + 1 < parts.count else { return path }
        return "/" + parts[...(i + 1)].joined(separator: "/")
    }

    // MARK: consent (APPHOST-B3)

    /// The Teams client that getAuthToken mints for (its consent is what
    /// AADSTS65001 asks for) and its registered native redirect.
    public static let teamsClientID = "1fec8e78-bce4-4aaf-ab1b-5451cc387264"
    public static let nativeRedirect = "https://login.microsoftonline.com/common/oauth2/nativeclient"

    /// A getAuthToken failure that a user consent can fix.
    public static func needsConsent(_ why: String) -> Bool {
        why.contains("AADSTS65001") || why.localizedCaseInsensitiveContains("consent_required")
    }

    /// Whether a consent-sheet callback URL is a real grant: the
    /// redirect back must carry an actual (nonempty) `code` query item
    /// and no `error` item. A substring test (`contains("code=")`) is
    /// not enough — an error page or a parameter merely mentioning the
    /// code would count as acceptance (msg-s2d M14). Core PKCE/state
    /// verification still happens when the code is redeemed; this only
    /// decides whether the sheet saw acceptance (vs cancel/deny).
    public static func consentGranted(callbackURL: String) -> Bool {
        guard let items = URLComponents(string: callbackURL)?.queryItems else { return false }
        guard items.contains(where: { $0.name == "code" && !($0.value?.isEmpty ?? true) }) else { return false }
        return !items.contains(where: { $0.name == "error" })
    }

    /// The Microsoft consent page for the Teams client to call `resource`
    /// (the user accepts there; the redirect back ends the sheet).
    public static func consentURL(resource: String, tenant: String, loginHint: String) -> URL? {
        var r = resource.trimmingCharacters(in: .whitespaces)
        while r.hasSuffix("/") { r.removeLast() }
        guard !r.isEmpty else { return nil }
        var c = URLComponents(string: "https://login.microsoftonline.com/")
        c?.path = "/\(tenant.isEmpty ? "organizations" : tenant)/oauth2/v2.0/authorize"
        c?.queryItems = [
            URLQueryItem(name: "client_id", value: teamsClientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: nativeRedirect),
            URLQueryItem(name: "scope", value: r.contains("/.default") ? r : r + "/.default"),
            URLQueryItem(name: "prompt", value: "consent"),
        ] + (loginHint.isEmpty ? [] : [URLQueryItem(name: "login_hint", value: loginHint)])
        return c?.url
    }

    /// Federated sign-in host from the tenant's own realm discovery
    /// (`userrealm` `AuthURL`), else nil (managed tenant).
    public static func federatedHost(realmJSON data: Data) -> String? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (o["NameSpaceType"] as? String)?.caseInsensitiveCompare("Federated") == .orderedSame,
              let auth = o["AuthURL"] as? String, let u = URL(string: auth), u.scheme?.lowercased() == "https",
              let h = u.host?.lowercased(), !h.isEmpty else { return nil }
        return h
    }

    // MARK: navigation allowlist

    /// Microsoft sign-in hosts: apps with their own OIDC login (Forms)
    /// must be able to round-trip through them in the frame.
    static let authHosts = ["login.microsoftonline.com", "login.microsoft.com", "login.live.com",
                            "login.windows.net"]

    /// Microsoft 365's own web hosts (Office, SharePoint, OneDrive, Loop):
    /// an app page that opens a file or site keeps it in the pane, as
    /// Teams does, whatever the app's validDomains list.
    static let microsoft365Hosts = ["office.com", "office.net", "sharepoint.com", "sharepoint.us",
                                    "onedrive.com", "cloud.microsoft", "microsoft365.com", "office365.com"]

    /// Manifest `validDomains` entry match: `contoso.com`,
    /// `*.contoso.com` (subdomains only), optional scheme/port/path.
    /// NOTE (msg-b04 B08): host-only. Callers that enforce credential or
    /// navigation origins must also check ports via `portsMatch(origin:pattern:)`.
    /// `domainMatches` alone discards ports by design for legacy callers/tests.
    public static func domainMatches(host: String, pattern raw: String) -> Bool {
        var p = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if let r = p.range(of: "://") { p = String(p[r.upperBound...]) }
        if let slash = p.firstIndex(of: "/") { p = String(p[..<slash]) }
        if let colon = p.firstIndex(of: ":") { p = String(p[..<colon]) }
        let h = host.lowercased()
        guard !p.isEmpty else { return false }
        if p.hasPrefix("*.") {
            let base = String(p.dropFirst(2))
            return !base.isEmpty && h.hasSuffix("." + base)
        }
        return h == p
    }

    /// Host + port of a `validDomains` pattern (`host`, `host:port`,
    /// `scheme://host:port/path`, `*.host`). Port nil = pattern carries none.
    static func patternHostAndPort(_ raw: String) -> (host: String, port: Int?) {
        var p = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if let r = p.range(of: "://") { p = String(p[r.upperBound...]) }
        if let slash = p.firstIndex(of: "/") { p = String(p[..<slash]) }
        // IPv6 literals contain colons; only treat the last colon with a
        // numeric suffix as a port separator for our manifest patterns.
        var host = p
        var port: Int? = nil
        if let colon = p.lastIndex(of: ":"), !p.hasPrefix("[") {
            let after = String(p[p.index(after: colon)...])
            if !after.isEmpty, after.allSatisfy({ $0.isNumber }), let v = Int(after), (1...65535).contains(v) {
                host = String(p[..<colon])
                port = v
            }
        }
        if host.hasPrefix("*.") { host = String(host.dropFirst(2)) }
        return (host, port)
    }

    /// Default port for a URL scheme (nil = unknown scheme).
    static func defaultPort(forScheme scheme: String) -> Int? {
        switch scheme.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    /// Effective port of an origin URL (explicit, else scheme default).
    static func effectivePort(of url: URL) -> Int? {
        if let p = url.port { return p }
        return url.scheme.map { defaultPort(forScheme: $0) } ?? nil
    }

    /// Port check for an origin URL against a manifest pattern (msg-b04 B08):
    /// a pattern that names a port requires the same effective port;
    /// a pattern without a port requires the origin's default port
    /// (non-default ports never match a port-less pattern). Host matching
    /// itself stays in `domainMatches`; callers must require both.
    static func portsMatch(origin: URL, pattern raw: String) -> Bool {
        let (_, patternPort) = patternHostAndPort(raw)
        let scheme = origin.scheme?.lowercased() ?? ""
        let originPort = effectivePort(of: origin)
        if let pp = patternPort {
            return originPort == pp
        }
        // No port in pattern: only default-port origins match.
        guard let def = defaultPort(forScheme: scheme) else { return false }
        return originPort == nil || originPort == def
    }

    /// Main-frame navigation stays in the app frame only for the app's
    /// own content host (https), its manifest validDomains (https),
    /// Microsoft sign-in (https), Microsoft 365 pages (https), the
    /// tenant's federated sign-in host (exact, https), and (iframe
    /// transport) the host page origin (https). `about:blank` (the
    /// WebKit initial document) stays; other exceptional types (`data:`,
    /// `blob:`, non-blank `about:`) belong to subframes, never the app
    /// frame. Everything else opens in the default browser.
    public static func allowsNavigation(_ url: URL, launch: TeamsAppLaunch, signInHosts: [String] = []) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "about" { return url.absoluteString == "about:blank" }
        if scheme == "data" || scheme == "blob" { return false }
        guard scheme == "https" || scheme == "http", let host = url.host?.lowercased() else { return false }
        let live = scheme == "https"
        if FramePolicy.hostMatches(host, authHosts) { return live }
        if live, FramePolicy.hostMatches(host, microsoft365Hosts) { return true }
        // The tenant's own federated sign-in host (exact, https only).
        if live, signInHosts.contains(host) { return true }
        if live, launch.transport == .iframe, host == "teams.microsoft.com" {
            // msg-b04 B07: relay origin only on its default port.
            if let port = effectivePort(of: url), port != 443 { return false }
            return true
        }
        if live, let content = contentHost(launch), host == content {
            // msg-b04 B08: content host match also requires port agreement.
            if let (ch, cp) = contentHostAndPort(launch) {
                let originPort = effectivePort(of: url)
                let want = cp ?? defaultPort(forScheme: scheme)
                if ch == host, originPort == want { return true }
                // Host matches but port does not: not allowed.
                if ch == host { return false }
            } else { return true }
        }
        if live { return launch.validDomains.contains {
            domainMatches(host: host, pattern: $0) && portsMatch(origin: url, pattern: $0)
        } }
        return false
    }

    /// The app's own web page (manifest / tab websiteUrl) as a stand-in
    /// for its blank Teams-embedded page: https, on the content page's
    /// host (so the same app and session), and a different page. Nil
    /// otherwise (a vendor or help site is no stand-in).
    public static func websiteURL(_ l: TeamsAppLaunch, _ c: TeamsJSAppContext) -> URL? {
        guard let t = l.websiteTemplate, let u = URL(string: expand(t, c)), u.scheme?.lowercased() == "https",
              let h = u.host?.lowercased(), let content = URL(string: expand(l.contentTemplate, c)),
              content.host?.lowercased() == h, u != content else { return nil }
        return u
    }

    /// The content page's host (placeholders do not affect it).
    public static func contentHost(_ launch: TeamsAppLaunch) -> String? {
        URL(string: expand(launch.contentTemplate, TeamsJSAppContext()))?.host?.lowercased()
    }

    /// Content origin host + effective port (placeholders empty).
    /// Nil when the template has no parseable https host.
    static func contentHostAndPort(_ launch: TeamsAppLaunch) -> (host: String, port: Int?)? {
        guard let u = URL(string: expand(launch.contentTemplate, TeamsJSAppContext())),
              u.scheme?.lowercased() == "https",
              let h = u.host?.lowercased() else { return nil }
        let port: Int? = u.port
        return (h, port)
    }

    /// Whether a page origin (`https://host[:port]`) belongs to the app
    /// (navigation allowlist; msg-b04 B08: host + port, not host alone).
    public static func isAppOrigin(_ origin: URL, launch: TeamsAppLaunch) -> Bool {
        guard origin.scheme?.lowercased() == "https", let host = origin.host?.lowercased() else { return false }
        if let (ch, cp) = contentHostAndPort(launch), host == ch {
            let originPort = effectivePort(of: origin)
            let want = cp ?? defaultPort(forScheme: "https")
            return originPort == want
        }
        return launch.validDomains.contains {
            domainMatches(host: host, pattern: $0) && portsMatch(origin: origin, pattern: $0)
        }
    }

    /// Exact credential origin for token brokering (msg-b04 B08, separate
    /// from navigation): https only, exact content host + effective port,
    /// else an exact validDomains host + port match. Never the auth,
    /// Microsoft 365, federated, or iframe-relay hosts that navigation
    /// allows. Callers must also require the manifest client/resource.
    public static func isCredentialOrigin(_ origin: URL, launch: TeamsAppLaunch) -> Bool {
        guard origin.scheme?.lowercased() == "https",
              let host = origin.host?.lowercased() else { return false }
        // Content origin first (exact host + port).
        if let (ch, cp) = contentHostAndPort(launch) {
            let originPort = effectivePort(of: origin)
            let want = cp ?? 443
            if host == ch { return originPort == want }
        }
        // Manifest domains with exact ports (wildcard hosts allowed, ports not).
        // Placeholder entries (`{...}`) never count as credential origins:
        // they expand per site and are validated after `resolved(_:_)`.
        for p in launch.validDomains {
            if p.contains("{") || p.contains("}") { continue }
            if domainMatches(host: host, pattern: p) && portsMatch(origin: origin, pattern: p) { return true }
        }
        return false
    }

    // MARK: native host failure signals (APPHOST-B3)

    /// `app.notifyFailure` / `notifyExpectedFailure` reasons that mean the
    /// app cannot run here. Throttling and Offline pass (retry later).
    public static func isFailure(_ fn: String, reason: String) -> Bool {
        if fn == "appInitialization.expectedFailure" { return !["Throttling", "Offline"].contains(reason) }
        return fn == "appInitialization.failure"
    }

    /// A main-frame URL that carries a Microsoft sign-in error (an
    /// `AADSTS` code, e.g. a redirect back with `error_description`):
    /// the short reason, else nil. Never includes the URL.
    public static func signInFailure(_ url: URL) -> String? {
        let raw = (url.query ?? "") + "#" + (url.fragment ?? "")
        let text = raw.removingPercentEncoding ?? raw
        guard let r = text.range(of: "AADSTS") else { return nil }
        let code = text[r.upperBound...].prefix { $0.isNumber }
        return code.isEmpty ? "sign-in error" : "sign-in error AADSTS\(code)"
    }

    // MARK: getAuthToken

    /// The resource `authentication.getAuthToken` mints for: the
    /// manifest's normalized `webApplicationInfo.resource` (as Teams
    /// does), else a requested resource whose host AND effective port
    /// match one of the app's validDomains (SharePoint-style apps).
    /// Nil = refuse (never mint a token for an arbitrary audience on an
    /// app's say-so).
    public static func authResource(requested: [String], launch: TeamsAppLaunch) -> String? {
        if let r = normalizedResource(launch.resource) { return r }
        for raw in requested {
            guard let u = URL(string: raw), u.scheme?.lowercased() == "https", let h = u.host else { continue }
            // msg-b04 B08: fallback resource host must match validDomains host AND port.
            if launch.validDomains.contains(where: {
                domainMatches(host: h, pattern: $0) && portsMatch(origin: u, pattern: $0)
            }) { return raw }
        }
        return nil
    }

    /// A token audience/resource in canonical form (trimmed, no trailing
    /// slash). Nil when it is not an `api://` or `https://` URL with a
    /// host: neither a manifest nor a page may name an opaque audience.
    public static func normalizedResource(_ raw: String?) -> String? {
        guard var r = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty else { return nil }
        while r.hasSuffix("/") { r.removeLast() }
        guard !r.isEmpty, let u = URL(string: r),
              let scheme = u.scheme?.lowercased(), !scheme.isEmpty, u.host != nil else { return nil }
        guard scheme == "https" || scheme == "api" else { return nil }
        return r
    }
}
