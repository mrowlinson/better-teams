// LinkPreview.swift — om-linkpreview lane: first-URL unfurl title row in bubbles.
//
// The first URL in a message unfurls to one title row under the bubble
// text: page title + host, fetched async, cached, https-only. Tap opens
// the cleaned URL through an injected opener (default: guarded browser
// open). Any failure — timeout, non-https, missing title, fetch error —
// collapses silently: the plain inline link stays, no row appears.
//
// Privacy: tracking params (utm_*, fbclid, gclid, …) are stripped before
// the fetch AND before the tap-open, so they are never sent anywhere.
// Only the remaining query survives; fragments are untouched (never sent
// to servers).
import AppKit
import Foundation
import Combine

/// One unfurled link: sanitized https URL + page title + host caption.
public struct LinkPreview: Sendable, Equatable {
    /// Fetch/open URL: https, tracking params stripped. Canonical cache key.
    public let url: String
    /// Page `<title>` (or og:title fallback), decoded, collapsed, capped.
    public let title: String
    /// Lowercased host for the caption row.
    public let host: String

    public init(url: String, title: String, host: String) {
        self.url = url
        self.title = title
        self.host = host
    }
}

public enum LinkPreviewError: Error, Sendable, Equatable {
    case noURL
    case notHTTPS
    case timeout
    case badResponse(String)
    case network(String)
    case noTitle
    /// Automatic third-party fetch refused: the user never opted into
    /// automatic unfurl (explicit tap-to-retry still fetches).
    case notApproved
}

/// Destination + transport policy for link-preview fetches (pure).
/// The byte cap bounds parsing; the LIVE fetcher below enforces the same
/// cap on the download itself (stream + cancel). Injected fetchers are
/// test/demo-controlled bytes, never the network.
public enum PreviewSecurity {
    /// Follows before the HTML sniff: `<title>` lives early.
    public static let maxRedirects = 5

    /// True when an https URL may be fetched at all: https, no userinfo,
    /// no explicit port, and a non-local host. DNS names that RESOLVE to
    /// private addresses cannot be checked without resolving (no network
    /// at this layer); the live fetcher re-validates every redirect hop,
    /// which is where short-link laundering happens.
    public static func allows(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        guard url.user == nil, url.password == nil, url.port == nil else { return false }
        guard let host = url.host, !host.isEmpty else { return false }
        return !isBlockedHost(host)
    }

    /// Loopback, private, link-local, multicast, unspecified, `localhost`
    /// and `.local` mDNS. Public DNS names pass here (see `allows`).
    public static func isBlockedHost(_ host: String) -> Bool {
        var h = host.lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        if h == "localhost" || h.hasSuffix(".localhost") { return true }
        if h == "local" || h.hasSuffix(".local") { return true }
        if h == "::1" || h == "::" || h == "0.0.0.0" { return true }
        if h.contains(":") {
            if h.hasPrefix("fe80:") || h.hasPrefix("fec0:") { return true }
            if h.hasPrefix("ff") { return true } // v6 multicast ff00::/8
        }
        let parts = h.split(separator: ".")
        guard parts.count == 4, parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return false }
        let n = parts.compactMap { UInt8($0) }
        guard n.count == 4 else { return true } // malformed numeric host
        if n[0] == 10 { return true }
        if n[0] == 127 { return true }
        if n[0] == 172, (16 ... 31).contains(n[1]) { return true }
        if n[0] == 192, n[1] == 168 { return true }
        if n[0] == 169, n[1] == 254 { return true }
        if n[0] == 0 || n[0] >= 224 { return true }
        return false
    }

    /// Redirect target for one hop: same transport/host policy, `https`
    /// only. Nil refuses the hop (the fetch collapses, nothing is sent
    /// onward). Host CHANGES are allowed (URL shorteners) — every hop
    /// re-checks.
    public static func validatedRedirect(to url: URL?, hops: Int) -> URL? {
        guard hops < maxRedirects, let url, allows(url) else { return nil }
        return url
    }

    /// HTML sniff: only markup pages are mined for a title.
    public static func isHTMLContentType(_ mime: String?) -> Bool {
        guard let m = mime?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
              !m.isEmpty else { return false }
        return m.contains("html")
    }
}

// MARK: - Parsing (pure)

public enum LinkPreviewParse {
    /// Title cap (bot-row parity: long titles truncate, never wrap forever).
    public static let maxTitleLength = 140

    /// Known click-ID params, stripped alongside every `utm_*` param.
    /// Matched case-insensitively; all other params survive.
    public static let trackingParams: Set<String> = [
        "fbclid", "gclid", "gbraid", "wbraid", "dclid", "msclkid",
        "mc_cid", "mc_eid", "igshid", "srsltid", "ttclid", "twclid",
        "_hsenc", "_hsmi", "irclickid", "vero_id", "mkt_tok",
    ]

    public static func isTrackingParam(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.hasPrefix("utm_") || trackingParams.contains(n)
    }

    /// Sanitized fetch/open URL, or nil for anything non-https (http,
    /// custom schemes, missing host, unparseable). Tracking params are
    /// dropped; every other param and the fragment survive.
    public static func sanitizedURL(from raw: String) -> URL? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: t),
              comps.scheme?.lowercased() == "https",
              let host = comps.host, !host.isEmpty
        else { return nil }
        var c = comps
        if let items = c.queryItems {
            let kept = items.filter { !isTrackingParam($0.name) }
            c.queryItems = kept.isEmpty ? nil : kept
        }
        return c.url
    }

    /// First URL candidate for a message: the first raw `<a href>` in raw
    /// order (authored links win — anchor text may hide the URL), else the
    /// first `https?://` span in the visible text. Returns the RAW string
    /// (still unsanitized — http candidates collapse later without ever
    /// fetching); nil when the message carries no link.
    public static func firstCandidate(for message: ChatMessage) -> String? {
        firstCandidate(content: message.content, raw: message.raw)
    }

    /// String-level candidate: `content` is the bubble-visible text.
    public static func firstCandidate(content: String, raw: String?) -> String? {
        if let raw, let href = MessageRender.links(in: raw).first?.href,
           !href.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return href
        }
        return firstURLSpan(in: content)
    }

    /// First `https?://…` span: cut at whitespace or an HTML/JSON/markdown
    /// delimiter, then trailing sentence punctuation (`. , ; : ! ?`) and
    /// unbalanced `)` are trimmed (balanced parens — Wikipedia-style —
    /// survive). Nil when no scheme is present.
    public static func firstURLSpan(in text: String) -> String? {
        var best: String.Index?
        for scheme in ["https://", "http://"] {
            if let r = text.range(of: scheme, options: .caseInsensitive),
               best == nil || r.lowerBound < best!
            {
                best = r.lowerBound
            }
        }
        guard let start = best else { return nil }
        var end = start
        while end < text.endIndex {
            let c = text[end]
            if c.isWhitespace || c == "\"" || c == "'" || c == "<" || c == ">"
                || c == "[" || c == "]" || c == "{" || c == "}" || c == "\\" || c == "`"
            {
                break
            }
            end = text.index(after: end)
        }
        var url = String(text[start ..< end])
        while let last = url.last, ".,;:!?".contains(last) {
            url.removeLast()
        }
        // Unbalanced trailing parens are sentence wrapping, not the URL.
        while url.hasSuffix(")"), !isParenBalanced(url) {
            url.removeLast()
        }
        guard !url.isEmpty, URL(string: url) != nil else { return nil }
        return url
    }

    /// True when every `)` in `s` is matched by an earlier `(`.
    static func isParenBalanced(_ s: String) -> Bool {
        var depth = 0
        for c in s {
            if c == "(" { depth += 1 }
            if c == ")" {
                depth -= 1
                if depth < 0 { return false }
            }
        }
        return true
    }

    /// Page title from HTML bytes: `<title>` first, `og:title` meta
    /// fallback. Tags stripped, entities decoded, whitespace collapsed to
    /// single spaces, capped at 140 chars. Nil when blank/absent.
    public static func title(fromHTML html: String) -> String? {
        if let raw = MessageRender.innerTexts(of: "title", in: html).first,
           let t = cleanTitle(raw)
        {
            return t
        }
        return ogTitle(in: html).flatMap(cleanTitle)
    }

    static func cleanTitle(_ raw: String) -> String? {
        let collapsed = MessageRender.decodeEntities(MessageRender.stripTags(raw))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maxTitleLength))
    }

    /// `content` of the first `<meta property/name="og:title" …>` tag.
    /// Tag/attr names are case-insensitive (same parser as img mining).
    static func ogTitle(in html: String) -> String? {
        var rest = html[...]
        while let s = rest.range(of: "<meta", options: .caseInsensitive),
              let gt = rest[s.upperBound...].firstIndex(of: ">")
        {
            let attrs = MessageRender.attributes(of: String(rest[s.lowerBound ... gt]))
            rest = rest[rest.index(after: gt)...]
            let key = (attrs["property"] ?? attrs["name"] ?? "").lowercased()
            if key == "og:title",
               let content = attrs["content"]?
               .trimmingCharacters(in: .whitespacesAndNewlines),
               !content.isEmpty
            {
                return content
            }
        }
        return nil
    }
}

// MARK: - Fetch + cache

public actor LinkPreviewCache {
    public static let shared = LinkPreviewCache()

    /// HTML byte source for a sanitized https URL. Injectable so tests
    /// never touch the network.
    public typealias Fetcher = @Sendable (URL) async throws -> Data

    /// Default per-fetch ceiling (the detached race AND the session
    /// config enforce it; see `preview(for:)`).
    public static let defaultTimeoutSeconds = 8.0
    /// Title mining reads at most this prefix (the `<title>` lives early).
    /// The live fetcher stops the DOWNLOAD here too (stream + cancel);
    /// injected fetchers are test/demo bytes, so the prefix bounds how
    /// much of them is parsed.
    public static let maxBytes = 262_144

    /// Stored previews past this count evict oldest-first.
    public static let maxEntries = 200
    /// UserDefaults key for the explicit automatic-unfurl opt-in.
    /// Default OFF: message-appear prefetch collapses until the user
    /// turns it on (tap-to-retry always fetches).
    public static let autoUnfurlKey = "linkPreviewAutoUnfurl"

    private struct Flight {
        /// Task identity: completions only apply to the entry they
        /// started (stale completions never clear a newer flight).
        let id: UUID
        let task: Task<LinkPreview, Error>
    }

    private var store: [String: LinkPreview] = [:]
    private var order: [String] = []
    private var inFlight: [String: Flight] = [:]
    /// Account/session generation: every reset invalidates earlier
    /// work. Stale completions may return to their own waiter but never
    /// refill the cache or clear a newer flight.
    private var accountGeneration = 0
    /// Explicit privacy choice for AUTOMATIC third-party fetches.
    public var automaticUnfurlAllowed: Bool

    public init() {
        automaticUnfurlAllowed =
            UserDefaults.standard.bool(forKey: Self.autoUnfurlKey)
    }

    /// Record the user's explicit automatic-unfurl choice (a Settings
    /// toggle binds here; message-appear prefetch honors it).
    public func setAutomaticUnfurlAllowed(_ v: Bool) {
        automaticUnfurlAllowed = v
        UserDefaults.standard.set(v, forKey: Self.autoUnfurlKey)
    }

    /// Live fetch: ephemeral (no cookies, no credentials, no cache),
    /// bot-honest user agent, https-only redirect revalidation at every
    /// hop, HTML content-type gate, and a hard download cap — the stream
    /// stops at `maxBytes`, so the cap bounds DOWNLOADED bytes, not just
    /// parsed ones. Local/private destinations never fetch. Non-2xx and
    /// non-HTML are bad responses (collapse).
    public static func liveFetcher(url: URL) async throws -> Data {
        guard PreviewSecurity.allows(url) else {
            throw LinkPreviewError.badResponse("blocked destination")
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.urlCredentialStorage = nil
        cfg.timeoutIntervalForRequest = defaultTimeoutSeconds
        cfg.timeoutIntervalForResource = defaultTimeoutSeconds
        let gate = RedirectGate()
        let session = URLSession(configuration: cfg, delegate: gate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: defaultTimeoutSeconds)
        req.setValue("OstMac/1.0 (link preview)", forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        let (stream, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse,
              (200 ... 299).contains(http.statusCode)
        else {
            throw LinkPreviewError.badResponse(
                "HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        guard PreviewSecurity.isHTMLContentType(http.mimeType) else {
            throw LinkPreviewError.badResponse("non-HTML content (\(http.mimeType ?? "?"))")
        }
        var out = Data()
        out.reserveCapacity(min(maxBytes, 32_768))
        for try await byte in stream {
            if out.count >= maxBytes { break }
            out.append(byte)
        }
        return out
    }

    /// Redirect gate: every hop re-validates transport + host (short-link
    /// laundering ends here). Non-https, local, or over-hop-count targets
    /// cancel the fetch.
    private final class RedirectGate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var hops = 0

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.lock()
            let n = hops
            hops += 1
            lock.unlock()
            guard let to = PreviewSecurity.validatedRedirect(to: request.url, hops: n) else {
                completionHandler(nil)
                return
            }
            var next = request
            next.url = to
            completionHandler(next)
        }
    }

    /// Cached preview for a sanitized-URL key, or nil (no fetch).
    public func cached(urlString: String) -> LinkPreview? {
        store[urlString]
    }

    /// Account switch (d1-accounts): bump the generation, drop cached
    /// previews + in-flight fetches (fetched under the old account's
    /// network context). Late completions from the old generation can
    /// still return to their own waiter but never repopulate.
    public func resetForAccount() {
        accountGeneration += 1
        for f in inFlight.values { f.task.cancel() }
        inFlight = [:]
        store = [:]
        order = []
    }

    /// Cached preview, fetching once on miss. Concurrent callers for the
    /// same sanitized URL share the in-flight fetch; failures are never
    /// cached (a retry refetches). Non-https input throws `.notHTTPS`
    /// WITHOUT fetching; local/private destinations throw `.badResponse`
    /// WITHOUT fetching; a slow fetcher throws `.timeout` — promptly,
    /// even for a fetcher that ignores cancellation. Automatic
    /// (message-appear) fetches require the explicit opt-in; explicit
    /// calls (tap-to-retry, `automatic: false`) always run.
    public func preview(
        for rawURL: String,
        fetcher: @escaping Fetcher = { try await LinkPreviewCache.liveFetcher(url: $0) },
        timeoutSeconds: Double = defaultTimeoutSeconds,
        automatic: Bool = false
    ) async throws -> LinkPreview {
        if automatic, !automaticUnfurlAllowed { throw LinkPreviewError.notApproved }
        guard let url = LinkPreviewParse.sanitizedURL(from: rawURL) else {
            throw LinkPreviewError.notHTTPS
        }
        guard PreviewSecurity.allows(url) else {
            throw LinkPreviewError.badResponse("blocked destination")
        }
        let key = url.absoluteString
        let gen = accountGeneration
        if let hit = store[key] { return hit }
        if let f = inFlight[key] { return try await f.task.value }
        let id = UUID()
        let task: Task<LinkPreview, Error> = Task {
            try await Self.fetch(url: url, fetcher: fetcher, timeoutSeconds: timeoutSeconds)
        }
        inFlight[key] = Flight(id: id, task: task)
        do {
            let p = try await task.value
            guard gen == accountGeneration, inFlight[key]?.id == id else {
                return p // stale generation/flight: deliver, never repopulate
            }
            insert(key: key, preview: p)
            inFlight[key] = nil
            return p
        } catch {
            if inFlight[key]?.id == id { inFlight[key] = nil }
            throw error
        }
    }

    /// Bounded store (FIFO eviction past `maxEntries`).
    private func insert(key: String, preview: LinkPreview) {
        if store[key] == nil { order.append(key) }
        store[key] = preview
        while order.count > Self.maxEntries {
            store[order.removeFirst()] = nil
        }
    }

    static func fetch(
        url: URL, fetcher: @escaping Fetcher, timeoutSeconds: Double
    ) async throws -> LinkPreview {
        let data: Data
        do {
            data = try await withTimeout(seconds: timeoutSeconds) { try await fetcher(url) }
        } catch let e as LinkPreviewError {
            throw e
        } catch {
            throw LinkPreviewError.network(String(describing: error))
        }
        let html = String(decoding: data.prefix(maxBytes), as: UTF8.self)
        guard let title = LinkPreviewParse.title(fromHTML: html) else {
            throw LinkPreviewError.noTitle
        }
        return LinkPreview(
            url: url.absoluteString,
            title: title,
            host: (url.host ?? "").lowercased())
    }

    /// Exactly-once resume + worker handles for the detached timeout
    /// race below. File scope (not local): Swift forbids local types in
    /// generic functions, and `onCancel` must reach the continuation.
    private final class CancelBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<T, Error>?
        private var settled = false
        private var worker: Task<Void, Never>?
        private var timer: Task<Void, Never>?

        /// Publish the continuation; a cancel that won the race resumes
        /// it immediately instead of leaving the waiter suspended.
        func setContinuation(_ c: CheckedContinuation<T, Error>) {
            lock.lock()
            if settled { lock.unlock(); c.resume(throwing: CancellationError()); return }
            cont = c
            lock.unlock()
        }

        func setWorker(_ t: Task<Void, Never>) {
            lock.lock(); worker = t; lock.unlock()
        }

        func setTimer(_ t: Task<Void, Never>) {
            lock.lock(); timer = t; lock.unlock()
        }

        /// First settler resumes; every later call (worker, timer,
        /// cancel) is a no-op.
        func settle(_ f: @Sendable @escaping (CheckedContinuation<T, Error>) -> Void) {
            lock.lock()
            guard !settled else { lock.unlock(); return }
            settled = true
            let c = cont
            cont = nil
            let w = worker
            let t = timer
            lock.unlock()
            if let c { f(c) }
            _ = (w, t)
        }

        func cancelWork() {
            lock.lock()
            let w = worker
            let t = timer
            lock.unlock()
            w?.cancel()
            t?.cancel()
        }
    }

    /// First-settled race: the operation, or `.timeout` after `seconds`.
    /// The race does NOT wait for the loser: both sides run as detached
    /// work behind one exactly-once continuation, so a noncooperative
    /// fetcher (ignores cancellation, wedges forever) cannot hold the
    /// timeout path open — the timeout still fires on time, and the late
    /// result applies to nothing (flight/account guards above).
    static func withTimeout<T: Sendable>(
        seconds: Double,
        _ op: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let box = CancelBox<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                box.setContinuation(cont)
                box.setWorker(Task.detached {
                    do {
                        let v = try await op()
                        box.settle { $0.resume(returning: v) }
                    } catch {
                        box.settle { $0.resume(throwing: error) }
                    }
                })
                box.setTimer(Task.detached {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                    box.settle { $0.resume(throwing: LinkPreviewError.timeout) }
                })
            }
        } onCancel: {
            // A cancelled waiter must not hang: resume cancelled exactly
            // once (a settled race no-ops here), then stop both sides.
            box.settle { $0.resume(throwing: CancellationError()) }
            box.cancelWork()
        }
    }
}

// MARK: - Load state (collapses silently)

/// Load state for one unfurl slot. `.collapsed` renders nothing — the
/// bubble's plain inline link is the fallback, so failures are silent.
public enum LinkPreviewPhase: Sendable, Equatable {
    case loading
    case loaded(LinkPreview)
    case collapsed
}

@MainActor
public final class LinkPreviewModel: ObservableObject {
    @Published public private(set) var phase: LinkPreviewPhase = .loading
    public private(set) var urlString: String
    private let cache: LinkPreviewCache
    private let fetcher: LinkPreviewCache.Fetcher
    private let timeoutSeconds: Double

    public init(
        urlString: String,
        cache: LinkPreviewCache = .shared,
        fetcher: LinkPreviewCache.Fetcher? = nil,
        timeoutSeconds: Double = LinkPreviewCache.defaultTimeoutSeconds
    ) {
        self.urlString = urlString
        self.cache = cache
        self.fetcher = fetcher ?? { try await LinkPreviewCache.liveFetcher(url: $0) }
        self.timeoutSeconds = timeoutSeconds
    }

    /// Load once; no-op unless still waiting on the first load.
    /// View-appear loads are AUTOMATIC third-party fetches: without the
    /// user's explicit unfurl opt-in they collapse (no request is sent).
    public func load(automatic: Bool = true) {
        guard phase == .loading else { return }
        Task { await reload(automatic: automatic) }
    }

    /// Resolve (or re-resolve): any error collapses to the plain link.
    /// Explicit retries (`automatic: false`, the default) always fetch.
    public func reload(automatic: Bool = false) async {
        phase = .loading
        do {
            let p = try await cache.preview(
                for: urlString, fetcher: fetcher, timeoutSeconds: timeoutSeconds,
                automatic: automatic)
            phase = .loaded(p)
        } catch {
            phase = .collapsed
        }
    }
}

// MARK: - Tap-open (injected, guarded default)

public enum LinkPreviewOpen {
    /// Guarded open target: the sanitized https URL, or nil for anything
    /// else (http/custom schemes never open from a preview row).
    public static func target(for preview: LinkPreview) -> URL? {
        guard let url = URL(string: preview.url),
              url.scheme?.lowercased() == "https"
        else { return nil }
        return url
    }

    /// Default tap: guarded browser open. Tests inject their own opener
    /// and never call this (no browser under test).
    public static func `default`(_ url: URL) {
        guard url.scheme?.lowercased() == "https" else { return }
        TeamsLinkRouter.open(url)
    }
}

// MARK: - Views (native macOS)

