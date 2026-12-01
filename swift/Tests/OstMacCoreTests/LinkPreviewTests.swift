// LinkPreviewTests.swift — om-linkpreview: candidate mining, https-only
// sanitize + tracking-strip, title parse, cache/dedupe, timeout, collapse.
import XCTest

@testable import OstMacCore

private final class PreviewURLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [String] = []
    func record(_ u: String) { lock.lock(); urls.append(u); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return urls }
}

@MainActor
final class LinkPreviewTests: XCTestCase {
    // MARK: - Candidate mining (parse)

    func testFirstCandidateFromContent() {
        let m = ChatMessage(
            id: "m", sender: "A", timestamp: "t",
            content: "see https://example.com/a and https://example.com/b")
        XCTAssertEqual(
            LinkPreviewParse.firstCandidate(for: m), "https://example.com/a")
    }

    func testFirstCandidatePrefersRawAnchor() {
        // Anchor text hides the URL: the authored href still unfurls.
        let m = ChatMessage(
            id: "m", sender: "A", timestamp: "t",
            content: "click here",
            raw: #"<p><a href="https://long.example/x?y=1">click here</a></p>"#)
        XCTAssertEqual(
            LinkPreviewParse.firstCandidate(for: m), "https://long.example/x?y=1")
    }

    func testFirstCandidateNone() {
        XCTAssertNil(LinkPreviewParse.firstCandidate(
            content: "no links here", raw: nil))
        XCTAssertNil(LinkPreviewParse.firstCandidate(
            content: "bare www.example.com has no scheme", raw: nil))
        XCTAssertNil(LinkPreviewParse.firstCandidate(content: "", raw: nil))
        let m = ChatMessage(id: "m", sender: "A", timestamp: "t", content: "hi")
        XCTAssertNil(LinkPreviewParse.firstCandidate(for: m))
    }

    func testFirstURLSpanTrimsSentencePunctuation() {
        XCTAssertEqual(
            LinkPreviewParse.firstURLSpan(in: "see https://example.com/page."),
            "https://example.com/page")
        XCTAssertEqual(
            LinkPreviewParse.firstURLSpan(in: "wow, https://example.com/a, ok?"),
            "https://example.com/a")
        XCTAssertEqual(
            LinkPreviewParse.firstURLSpan(in: "(https://example.com/wrapped)"),
            "https://example.com/wrapped")
        // Balanced parens (Wikipedia-style) survive.
        XCTAssertEqual(
            LinkPreviewParse.firstURLSpan(in: "https://example.com/wiki/X_(disambig) here"),
            "https://example.com/wiki/X_(disambig)")
    }

    func testFirstURLSpanHttpIsStillACandidate() {
        // http surfaces as a candidate; the sanitizer collapses it later
        // without ever fetching (collapse test pins the no-fetch part).
        XCTAssertEqual(
            LinkPreviewParse.firstURLSpan(in: "old http://example.com/x link"),
            "http://example.com/x")
    }

    // MARK: - Sanitize (https-only, no tracking params)

    func testSanitizedKeepsHTTPS() {
        let url = LinkPreviewParse.sanitizedURL(from: "https://example.com/a?x=1#frag")
        XCTAssertEqual(url?.absoluteString, "https://example.com/a?x=1#frag")
    }

    func testSanitizedStripsTrackingParams() {
        let url = LinkPreviewParse.sanitizedURL(from:
            "https://example.com/p?utm_source=x&x=1&fbclid=abc&GCLID=def&utm_medium=y")
        XCTAssertEqual(url?.absoluteString, "https://example.com/p?x=1")
    }

    func testSanitizedDropsEmptyQuery() {
        let url = LinkPreviewParse.sanitizedURL(from: "https://example.com/p?utm_source=x")
        XCTAssertEqual(url?.absoluteString, "https://example.com/p")
    }

    func testSanitizedRejectsNonHTTPS() {
        XCTAssertNil(LinkPreviewParse.sanitizedURL(from: "http://example.com/x"))
        XCTAssertNil(LinkPreviewParse.sanitizedURL(from: "ftp://example.com/x"))
        XCTAssertNil(LinkPreviewParse.sanitizedURL(from: "file:///etc/passwd"))
        XCTAssertNil(LinkPreviewParse.sanitizedURL(from: "not a url"))
        XCTAssertNil(LinkPreviewParse.sanitizedURL(from: ""))
        XCTAssertNil(LinkPreviewParse.sanitizedURL(from: "https://"))
    }

    func testSanitizedAcceptsUppercaseScheme() {
        let url = LinkPreviewParse.sanitizedURL(from: "HTTPS://Example.COM/X")
        XCTAssertEqual(url?.scheme?.lowercased(), "https")
        XCTAssertNotNil(url?.host)
    }

    // MARK: - Title parse

    func testTitleFromTitleTag() {
        let html = "<html><head><title>  Hello  World </title></head></html>"
        XCTAssertEqual(LinkPreviewParse.title(fromHTML: html), "Hello World")
    }

    func testTitleDecodesEntitiesAndCollapses() {
        let html = "<TITLE>Fish &amp; Chips\n\tSpecial</TITLE>"
        XCTAssertEqual(LinkPreviewParse.title(fromHTML: html), "Fish & Chips Special")
    }

    func testTitleCapsLength() {
        let long = String(repeating: "a", count: 500)
        let html = "<title>\(long)</title>"
        let got = LinkPreviewParse.title(fromHTML: html)
        XCTAssertEqual(got?.count, LinkPreviewParse.maxTitleLength)
    }

    func testTitleFallsBackToOgTitle() {
        let html = """
        <html><head><meta property="og:title" content="OG &quot;Title&quot;"></head></html>
        """
        XCTAssertEqual(LinkPreviewParse.title(fromHTML: html), "OG \"Title\"")
    }

    func testTitlePrefersTitleTagOverOg() {
        let html = """
        <title>Real</title><meta name="og:title" content="OG">
        """
        XCTAssertEqual(LinkPreviewParse.title(fromHTML: html), "Real")
    }

    func testTitleNilWhenAbsent() {
        XCTAssertNil(LinkPreviewParse.title(fromHTML: "<html><body>no title</body></html>"))
        XCTAssertNil(LinkPreviewParse.title(fromHTML: "<title>   </title>"))
        XCTAssertNil(LinkPreviewParse.title(fromHTML: ""))
    }

    // MARK: - Cache

    func testCacheFetchesOnce() async throws {
        let cache = LinkPreviewCache()
        let calls = Counter()
        let html = Data("<title>Cached</title>".utf8)
        let fetcher: LinkPreviewCache.Fetcher = { _ in calls.inc(); return html }
        let a = try await cache.preview(for: "https://example.com/p", fetcher: fetcher)
        let b = try await cache.preview(for: "https://example.com/p", fetcher: fetcher)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.title, "Cached")
        XCTAssertEqual(a.host, "example.com")
        XCTAssertEqual(calls.count, 1)
    }

    func testCacheKeysOnSanitizedURL() async throws {
        // Tracking variants share one entry; the fetcher only ever sees
        // the cleaned URL (no tracking params sent).
        let cache = LinkPreviewCache()
        let seen = PreviewURLBox()
        let fetcher: LinkPreviewCache.Fetcher = {
            seen.record($0.absoluteString)
            return Data("<title>T</title>".utf8)
        }
        _ = try await cache.preview(
            for: "https://example.com/p?utm_source=x&fbclid=y", fetcher: fetcher)
        _ = try await cache.preview(for: "https://example.com/p", fetcher: fetcher)
        XCTAssertEqual(seen.all, ["https://example.com/p"])
    }

    private final class OpenGate: @unchecked Sendable {
        private let lock = NSLock()
        private var _open = false
        var isOpen: Bool { lock.withLock { _open } }
        func open() { lock.withLock { _open = true } }
    }

    func testCacheDedupesConcurrentFetch() async throws {
        let cache = LinkPreviewCache()
        let calls = Counter()
        let gate = OpenGate()
        let fetcher: LinkPreviewCache.Fetcher = { _ in
            calls.inc()
            // Hold the fetch open until all three callers have been issued
            // (gate, not a wall-clock window): the later two must join the
            // in-flight task instead of starting their own.
            let t0 = DispatchTime.now().uptimeNanoseconds
            while !gate.isOpen, DispatchTime.now().uptimeNanoseconds &- t0 < 60_000_000_000 {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            return Data("<title>D</title>".utf8)
        }
        async let a = cache.preview(for: "https://example.com/c", fetcher: fetcher)
        async let b = cache.preview(for: "https://example.com/c", fetcher: fetcher)
        async let c = cache.preview(for: "https://example.com/c", fetcher: fetcher)
        // Let the three child tasks reach the cache (yield count, not time).
        for _ in 0 ..< 500 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 200_000_000) // let b and c reach the cache and join the in-flight fetch
        gate.open()
        let got = try await [a, b, c]
        XCTAssertEqual(got.map(\.title), ["D", "D", "D"])
        XCTAssertEqual(calls.count, 1)
    }

    func testCacheFailureNotCached() async {
        let cache = LinkPreviewCache()
        let calls = Counter()
        let fetcher: LinkPreviewCache.Fetcher = { _ in
            calls.inc()
            throw LinkPreviewError.network("boom")
        }
        for _ in 0 ..< 2 {
            do {
                _ = try await cache.preview(for: "https://example.com/f", fetcher: fetcher)
                XCTFail("expected throw")
            } catch { /* expected */ }
        }
        XCTAssertEqual(calls.count, 2)
    }

    // MARK: - Timeout

    func testTimeoutThrows() async {
        let cache = LinkPreviewCache()
        let fetcher: LinkPreviewCache.Fetcher = { _ in
            try await Task.sleep(nanoseconds: 60_000_000_000) // wedge: outlives the 50 ms deadline under any load
            return Data("<title>slow</title>".utf8)
        }
        do {
            _ = try await cache.preview(
                for: "https://example.com/slow", fetcher: fetcher, timeoutSeconds: 0.05)
            XCTFail("expected timeout")
        } catch let e as LinkPreviewError {
            XCTAssertEqual(e, .timeout)
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testFastFetcherBeatsTimeout() async throws {
        let cache = LinkPreviewCache()
        let p = try await cache.preview(
            for: "https://example.com/fast",
            fetcher: { _ in Data("<title>Fast</title>".utf8) },
            timeoutSeconds: 5)
        XCTAssertEqual(p.title, "Fast")
    }

    // MARK: - Collapse (silent: plain link stays, no row)

    func testModelLoads() async {
        let model = LinkPreviewModel(
            urlString: "https://example.com/ok",
            cache: LinkPreviewCache(),
            fetcher: { _ in Data("<title>OK</title>".utf8) })
        XCTAssertEqual(model.phase, .loading)
        await model.reload()
        XCTAssertEqual(
            model.phase,
            .loaded(LinkPreview(
                url: "https://example.com/ok", title: "OK", host: "example.com")))
    }

    func testModelCollapsesOnFetchError() async {
        let model = LinkPreviewModel(
            urlString: "https://example.com/err",
            cache: LinkPreviewCache(),
            fetcher: { _ in throw LinkPreviewError.network("down") })
        await model.reload()
        XCTAssertEqual(model.phase, .collapsed)
    }

    func testModelCollapsesOnTimeout() async {
        let model = LinkPreviewModel(
            urlString: "https://example.com/slow",
            cache: LinkPreviewCache(),
            fetcher: { _ in
                try await Task.sleep(nanoseconds: 60_000_000_000) // wedge: outlives the 50 ms deadline under any load
                return Data("<title>x</title>".utf8)
            },
            timeoutSeconds: 0.05)
        await model.reload()
        XCTAssertEqual(model.phase, .collapsed)
    }

    func testModelCollapsesOnNonHTTPSWithoutFetching() async {
        let calls = Counter()
        let model = LinkPreviewModel(
            urlString: "http://example.com/plain",
            cache: LinkPreviewCache(),
            fetcher: { _ in calls.inc(); return Data() })
        await model.reload()
        XCTAssertEqual(model.phase, .collapsed)
        XCTAssertEqual(calls.count, 0) // never fetched
    }

    func testModelCollapsesOnMissingTitle() async {
        let model = LinkPreviewModel(
            urlString: "https://example.com/notitle",
            cache: LinkPreviewCache(),
            fetcher: { _ in Data("<html><body>no title</body></html>".utf8) })
        await model.reload()
        XCTAssertEqual(model.phase, .collapsed)
    }

    // MARK: - Open guard (injected opener; default never runs under test)

    func testOpenTargetHTTPSOnly() {
        let ok = LinkPreview(url: "https://example.com/x", title: "T", host: "example.com")
        XCTAssertEqual(
            LinkPreviewOpen.target(for: ok)?.absoluteString, "https://example.com/x")
        let http = LinkPreview(url: "http://example.com/x", title: "T", host: "example.com")
        XCTAssertNil(LinkPreviewOpen.target(for: http))
        let weird = LinkPreview(url: "javascript:alert(1)", title: "T", host: "")
        XCTAssertNil(LinkPreviewOpen.target(for: weird))
    }

    // MARK: - review-misc1: destination policy, privacy, generations

    func testBlockedHosts() {
        for host in ["localhost", "x.localhost", "intranet.local", "127.0.0.1",
                     "10.0.0.5", "192.168.1.1", "172.20.4.9", "169.254.9.9",
                     "::1", "fe80::1", "ff02::1"]
        {
            XCTAssertTrue(PreviewSecurity.isBlockedHost(host), host)
        }
        for host in ["example.com", "ffoo.com", "sharepoint.com", "8.8.8.8"] {
            XCTAssertFalse(PreviewSecurity.isBlockedHost(host), host)
        }
        XCTAssertFalse(PreviewSecurity.allows(URL(string: "http://example.com/x")!))
        XCTAssertFalse(PreviewSecurity.allows(URL(string: "https://127.0.0.1/x")!))
        XCTAssertFalse(PreviewSecurity.allows(URL(string: "https://user@example.com/x")!))
        XCTAssertFalse(PreviewSecurity.allows(URL(string: "https://example.com:8443/x")!))
        XCTAssertTrue(PreviewSecurity.allows(URL(string: "https://example.com/x")!))
        XCTAssertTrue(PreviewSecurity.isHTMLContentType("text/html; charset=utf-8"))
        XCTAssertTrue(PreviewSecurity.isHTMLContentType("application/xhtml+xml"))
        XCTAssertFalse(PreviewSecurity.isHTMLContentType("application/pdf"))
        XCTAssertFalse(PreviewSecurity.isHTMLContentType(nil))
        XCTAssertNil(PreviewSecurity.validatedRedirect(
            to: URL(string: "http://example.com/"), hops: 0))
        XCTAssertNil(PreviewSecurity.validatedRedirect(
            to: URL(string: "https://127.0.0.1/"), hops: 0))
        XCTAssertNil(PreviewSecurity.validatedRedirect(
            to: URL(string: "https://example.com/"), hops: 5))
        XCTAssertNotNil(PreviewSecurity.validatedRedirect(
            to: URL(string: "https://example.com/"), hops: 0))
    }

    func testBlockedDestinationNeverFetches() async {
        let cache = LinkPreviewCache()
        let calls = Counter()
        let fetcher: LinkPreviewCache.Fetcher = { _ in calls.inc(); return Data() }
        for raw in ["https://127.0.0.1/p", "https://10.1.2.3/p", "https://me.local/p"] {
            do {
                _ = try await cache.preview(for: raw, fetcher: fetcher)
                XCTFail("expected refusal for \(raw)")
            } catch let e as LinkPreviewError {
                XCTAssertEqual(e, .badResponse("blocked destination"), raw)
            } catch {
                XCTFail("wrong error for \(raw): \(error)")
            }
        }
        XCTAssertEqual(calls.count, 0)
    }

    func testAutomaticFetchRequiresOptIn() async {
        let cache = LinkPreviewCache()
        await cache.setAutomaticUnfurlAllowed(false)
        let calls = Counter()
        let fetcher: LinkPreviewCache.Fetcher = { _ in
            calls.inc(); return Data("<title>A</title>".utf8)
        }
        do {
            _ = try await cache.preview(for: "https://example.com/a", fetcher: fetcher, automatic: true)
            XCTFail("expected .notApproved")
        } catch let e as LinkPreviewError {
            XCTAssertEqual(e, .notApproved)
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertEqual(calls.count, 0)
        await cache.setAutomaticUnfurlAllowed(true)
        let p = try? await cache.preview(for: "https://example.com/a", fetcher: fetcher, automatic: true)
        XCTAssertEqual(p?.title, "A")
        XCTAssertEqual(calls.count, 1)
        await cache.setAutomaticUnfurlAllowed(false)
    }

    func testModelAutomaticLoadCollapsesWithoutOptIn() async {
        let cache = LinkPreviewCache()
        await cache.setAutomaticUnfurlAllowed(false)
        let calls = Counter()
        let model = LinkPreviewModel(
            urlString: "https://example.com/auto", cache: cache,
            fetcher: { _ in calls.inc(); return Data("<title>A</title>".utf8) })
        model.load() // automatic by default: must collapse, never fetch
        let t0 = DispatchTime.now().uptimeNanoseconds
        while model.phase == .loading,
              Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1e9 < TestWait.hangCeiling
        {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(model.phase, .collapsed)
        XCTAssertEqual(calls.count, 0)
        await model.reload() // explicit retry always fetches
        XCTAssertEqual(
            model.phase,
            .loaded(LinkPreview(url: "https://example.com/auto", title: "A", host: "example.com")))
    }

    func testNoncooperativeFetcherStillTimesOut() async {
        let cache = LinkPreviewCache()
        // Swallows cancellation for ~2s: the old task-group race would
        // hold the timeout path open that long.
        let fetcher: LinkPreviewCache.Fetcher = { _ in
            for _ in 0 ..< 200 { try? await Task.sleep(nanoseconds: 10_000_000) }
            return Data("<title>late</title>".utf8)
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            _ = try await cache.preview(
                for: "https://example.com/wedge", fetcher: fetcher, timeoutSeconds: 0.05)
            XCTFail("expected timeout")
        } catch let e as LinkPreviewError {
            XCTAssertEqual(e, .timeout)
        } catch {
            XCTFail("wrong error: \(error)")
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1e9
        XCTAssertLessThan(elapsed, 1.5, "timeout must fire without waiting for the wedged fetcher")
    }

    func testResetInvalidatesOldCompletion() async throws {
        let cache = LinkPreviewCache()
        let gate = OpenGate()
        let fetcher: LinkPreviewCache.Fetcher = { _ in
            let t0 = DispatchTime.now().uptimeNanoseconds
            while !gate.isOpen, DispatchTime.now().uptimeNanoseconds &- t0 < 60_000_000_000 {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            return Data("<title>OLD</title>".utf8)
        }
        async let old: LinkPreview? = try? await cache.preview(
            for: "https://example.com/r", fetcher: fetcher)
        for _ in 0 ..< 500 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 200_000_000) // let the flight register
        await cache.resetForAccount() // cancels the old flight mid-fetch
        gate.open()
        let got = await old // cancelled waiter delivers nothing, nothing repopulates
        XCTAssertNil(got)
        let stale = await cache.cached(urlString: "https://example.com/r")
        XCTAssertNil(stale)
        _ = try await cache.preview(
            for: "https://example.com/r",
            fetcher: { _ in Data("<title>NEW</title>".utf8) })
        let fresh = await cache.cached(urlString: "https://example.com/r")
        XCTAssertEqual(fresh?.title, "NEW")
    }

    func testCacheBoundsEntries() async throws {
        let cache = LinkPreviewCache()
        let fetcher: LinkPreviewCache.Fetcher = { url in
            Data("<title>\(url.path)</title>".utf8)
        }
        for i in 0 ..< (LinkPreviewCache.maxEntries + 1) {
            _ = try await cache.preview(for: "https://example.com/e\(i)", fetcher: fetcher)
        }
        let evicted = await cache.cached(urlString: "https://example.com/e0")
        XCTAssertNil(evicted)
        let kept = await cache.cached(urlString: "https://example.com/e\(LinkPreviewCache.maxEntries)")
        XCTAssertNotNil(kept)
    }
}
