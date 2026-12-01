// ReviewMsgP03Tests.swift — lane msg-p03 (P2-B05 read isolation,
// P2-B06 media-flight isolation). Synthetic data only; no network,
// no accounts, no keychain.
import XCTest

@testable import OstMacCore

/// Blocking fake HTTP read with an explicit hold gate, so a cache
/// clear / account reset can be landed deterministically mid-fetch.
final class MsgP03GatedFetcher: ReadFetcher, @unchecked Sendable {
    private let lock = NSLock()
    private var _entered = 0
    private var _released = false
    var routes: [String: (Int, String)] = [:]

    var entered: Int { lock.lock(); defer { lock.unlock() }; return _entered }
    func release() { lock.lock(); _released = true; lock.unlock() }

    func get(url: URL, headers: [String: String]) throws -> ReadHTTPResponse {
        lock.lock()
        _entered += 1
        lock.unlock()
        while true {
            lock.lock()
            let open = _released
            lock.unlock()
            if open { break }
            Thread.sleep(forTimeInterval: 0.002)
        }
        guard let (status, body) = routes[url.absoluteString] else {
            throw CoreCallError.failed("unstubbed \(url.absoluteString)")
        }
        return ReadHTTPResponse(status: status, data: Data(body.utf8))
    }
}

final class ReviewMsgP03Tests: XCTestCase {
    static let now: UInt64 = 1_760_000_000
    static let graph = "https://graph.microsoft.com/v1.0"

    var store: MemoryTokenStore!
    var http: MsgP03GatedFetcher!
    var grants: StubGrantFetcher!

    override func setUp() {
        super.setUp()
        CoreReads.teamsCacheClear()
        store = MemoryTokenStore(now: { Self.now })
        http = MsgP03GatedFetcher()
        grants = StubGrantFetcher()
    }

    override func tearDown() {
        CoreReads.teamsCacheClear()
        super.tearDown()
    }

    func ctx() -> ReadContext {
        ReadContext(store: store, http: http, refresher: grants, now: { Self.now })
    }

    func signIn(profile: String) {
        try! store.save(TokenSlots(
            accessToken: StoredTokenValue(
                token: "FIXTURE-AAD", now: Self.now, expiresIn: 3_600
            ),
            refreshToken: "FIXTURE-RT",
            graphToken: StoredTokenValue(
                token: "FIXTURE-GRAPH", now: Self.now, expiresIn: 3_600
            )
        ), profile: profile)
    }

    // MARK: - P2-B05: a clear landing mid-fetch must not repopulate

    func testTeamsStaleFetchDoesNotRepopulateAfterClear() async throws {
        signIn(profile: "p1")
        http.routes[Self.graph + "/me/joinedTeams"] = (200, #"{"value":[]}"#)
        let c = ctx()
        var fetches = 0
        let first = Task {
            try CoreReads.teams(profile: "p1", fetch: {
                fetches += 1
                return try CoreReads.teams(profile: "p1", ctx: c)
            })
        }
        let entered = await TestWait.until { self.http.entered > 0 }
        XCTAssertTrue(entered, "fetch must be in flight before the clear lands")
        CoreReads.teamsCacheClear() // sign-out/new-sign-in landing mid-fetch
        http.release()
        let resp = try await first.value
        XCTAssertTrue(resp.ok, "the waiter still gets its own response")
        // The stale completion must not have repopulated: the next
        // read refetches instead of serving the old bytes.
        let again = try CoreReads.teams(profile: "p1", fetch: {
            fetches += 1
            return try CoreReads.teams(profile: "p1", ctx: c)
        })
        XCTAssertTrue(again.ok)
        XCTAssertEqual(fetches, 2, "stale completion must not repopulate the cache")
    }

    // MARK: - P2-B05: coalescer slots isolate accounts + generations

    func testMessagesKeysIsolateAccountResourceAndGeneration() {
        let profile = "__msg_p03__"
        let a = RustCore.messagesKey(chatID: "19:x", limit: 50, profile: profile)
        XCTAssertNotEqual(
            a, RustCore.messagesKey(chatID: "19:x", limit: 50, profile: "__msg_p03_other__"),
            "same chat, different account: different slot")
        XCTAssertNotEqual(
            a, RustCore.messagesKey(chatID: "19:y", limit: 50, profile: profile),
            "same account, different chat: different slot")
        XCTAssertNotEqual(
            a, RustCore.messagesKey(chatID: "19:x", limit: 25, profile: profile),
            "same chat, different params: different slot")
        DeviceAuth.Sessions.drop(profile: profile) // logout/login rotation
        XCTAssertNotEqual(
            a, RustCore.messagesKey(chatID: "19:x", limit: 50, profile: profile),
            "same account, new credential generation: different slot")
        let pa = RustCore.messagesPageKey(
            chatID: "19:x", pageToken: "t", limit: 50, profile: profile)
        XCTAssertNotEqual(
            pa, RustCore.messagesPageKey(
                chatID: "19:x", pageToken: "t", limit: 50,
                profile: "__msg_p03_other__"),
            "page slots isolate accounts too")
        XCTAssertNotEqual(
            pa, RustCore.messagesPageKey(
                chatID: "19:x", pageToken: "u", limit: 50, profile: profile),
            "page slots isolate page tokens too")
    }

    // MARK: - P2-B05: an account move across the read discards it

    func testVerifyActiveProfileStableThrowsOnSwitch() throws {
        let key = AccountStore.activeKey
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: key)
        defer {
            if let saved { defaults.set(saved, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        let before = CoreLocal.activeProfileID()
        XCTAssertNoThrow(try RustCore.verifyActiveProfileStable(before: before))
        defaults.set(before == "__msg_p03_moved__" ? "__msg_p03_stayed__" : "__msg_p03_moved__",
                     forKey: key)
        XCTAssertThrowsError(try RustCore.verifyActiveProfileStable(before: before),
                              "a mid-read account move must discard, never deliver")
    }

    // MARK: - P2-B06: a late fetch writes nothing into the new account

    private func testAccountDir(_ id: String) -> URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return AccountProfile.dir(
            RichMediaCache.diskDirBaseURL(under: base), for: id)
    }

    func testStaleMediaFetchDoesNotPublishAfterReset() async throws {
        let accountID = "__msg_p03_B__"
        defer { if let u = testAccountDir(accountID) { try? FileManager.default.removeItem(at: u) } }
        let cache = RichMediaCache(diskDir: nil, memory: .pinned)
        let calls = Counter()
        let release = Counter()
        let aBytes = Data([1, 2, 3])
        let bBytes = Data([4, 5, 6])
        let fetcher: RichMediaCache.Fetcher = { _ in
            calls.inc()
            await TestWait.until { release.count > 0 }
            return aBytes
        }
        let stale = Task {
            try await cache.data(
                url: "https://h/x.png", messageID: "m1", fetcher: fetcher)
        }
        let entered = await TestWait.until { calls.count > 0 }
        XCTAssertTrue(entered, "fetch must be in flight before the account reset")
        await cache.resetForAccount(accountID)
        release.inc()
        let delivered = try await stale.value
        XCTAssertEqual(delivered, aBytes, "the stale waiter still gets its own bytes")
        let published = await cache.cached(url: "https://h/x.png", messageID: "m1")
        XCTAssertNil(published, "stale bytes must not reach the new account's memory cache")
        if let dir = testAccountDir(accountID),
           let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            XCTAssertTrue(names.isEmpty, "stale bytes must not reach the new account's disk dir")
        }
        let fresh = try await cache.data(
            url: "https://h/x.png", messageID: "m1", fetcher: { _ in bBytes })
        XCTAssertEqual(fresh, bBytes, "the next read refetches under the new account")
        XCTAssertEqual(calls.count, 1, "no duplicate fetch for the stale key")
        let cachedFresh = await cache.cached(url: "https://h/x.png", messageID: "m1")
        XCTAssertEqual(cachedFresh, bBytes)
    }

    // MARK: - P2-B06: an obsolete failure removes nothing newer

    func testObsoleteMediaFailureDoesNotClearReplacementFlight() async throws {
        let accountID = "__msg_p03_C__"
        defer { if let u = testAccountDir(accountID) { try? FileManager.default.removeItem(at: u) } }
        let cache = RichMediaCache(diskDir: nil, memory: .pinned)
        let calls = Counter()
        let releaseFail = Counter()
        let releaseOK = Counter()
        let bBytes = Data([7, 7, 7])
        let failing: RichMediaCache.Fetcher = { _ in
            calls.inc()
            await TestWait.until { releaseFail.count > 0 }
            throw MediaFetchError.failed("stale flight")
        }
        let succeeding: RichMediaCache.Fetcher = { _ in
            calls.inc()
            await TestWait.until { releaseOK.count > 0 }
            return bBytes
        }
        let obsolete = Task {
            try? await cache.data(
                url: "https://h/y.png", messageID: "m2", fetcher: failing)
        }
        let obsoleteFlying = await TestWait.until { calls.count == 1 }
        XCTAssertTrue(obsoleteFlying, "obsolete fetch must be in flight before the account reset")
        await cache.resetForAccount(accountID)
        let replacement = Task {
            try await cache.data(
                url: "https://h/y.png", messageID: "m2", fetcher: succeeding)
        }
        let replacementFlying = await TestWait.until { calls.count == 2 }
        XCTAssertTrue(replacementFlying,
                      "replacement flight must start before the obsolete one fails")
        // Settle: the replacement's slot store runs synchronously ahead
        // of its first suspension, so generous scheduling here means
        // the obsolete failure below truly lands on an occupied slot.
        for _ in 0 ..< 500 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 100_000_000)
        releaseFail.inc()
        _ = await obsolete.value // stale failure lands; replacement slot must survive
        let joiner = Task {
            try await cache.data(
                url: "https://h/y.png", messageID: "m2",
                fetcher: { _ in
                    calls.inc()
                    return Data([9])
                })
        }
        for _ in 0 ..< 500 { await Task.yield() }
        releaseOK.inc()
        let replaced = try await replacement.value
        XCTAssertEqual(replaced, bBytes)
        let joined = try await joiner.value
        XCTAssertEqual(joined, bBytes,
                       "a late joiner must share the replacement flight")
        XCTAssertEqual(calls.count, 2, "obsolete failure must not evict the replacement flight")
    }
}
