// HistoryLoadTests.swift — histload: cached-first open, bounded newest
// fetch, lazy older pages, cursor fallback, cancel on switch, snapshot
// persistence. Core calls go through a scripted runner (no network).
import Foundation
import XCTest

@testable import OstMacCore

/// Scripted core runner: whoami → "Me"; every messages / messagesPage
/// call pops the next scripted page (after `delay`). Never runs the op.
private final class ScriptedRunner: AccountCoreRunner, @unchecked Sendable {
    struct Fail: Error {}
    private let lock = NSLock()
    private var script: [Result<MessagesResponse, Error>]
    private var calls = 0
    private var done = 0
    let delay: TimeInterval
    /// Unscripted calls: a fresh 2-message page per call (`cN-a/b`).
    let generate: Bool

    init(_ script: [Result<MessagesResponse, Error>] = [], delay: TimeInterval = 0, generate: Bool = false) {
        self.script = script
        self.delay = delay
        self.generate = generate
    }

    var pageCalls: Int { lock.withLock { calls } }
    /// Page calls whose (delayed) result has been handed back to the store.
    var finishedCalls: Int { lock.withLock { done } }

    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        if T.self == String.self { return "Me" as! T }
        guard T.self == MessagesResponse.self else { throw Fail() }
        let next: Result<MessagesResponse, Error> = lock.withLock {
            calls += 1
            if !script.isEmpty { return script.removeFirst() }
            if generate {
                let n = calls
                return .success(page(["c\(n)-a", "c\(n)-b"], token: "t\(n)"))
            }
            return .success(page([], token: nil))
        }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        lock.withLock { done += 1 }
        return try next.get() as! T
    }
}

/// D5/D6: the first newest-page GET parks on `gate` (the test injects
/// arrivals mid-flight, then releases); later calls pop `pages`.
/// `done` counts handed-back pages.
private final class FirstCallGateRunner: AccountCoreRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var _done = 0
    var done: Int { lock.withLock { _done } }
    var pages: [MessagesResponse] = []
    let gate = DispatchSemaphore(value: 0)

    private struct Fail: Error {}

    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        if T.self == String.self { return "Me" as! T }
        guard T.self == MessagesResponse.self else { throw Fail() }
        let n = lock.withLock { calls += 1; return calls }
        if n == 1 { gate.wait() }
        let p = lock.withLock { pages.isEmpty ? page([], token: nil) : pages.removeFirst() }
        lock.withLock { _done += 1 }
        return p as! T
    }
}

private func msg(_ id: String, _ content: String = "x", ts: String = "2020-01-01T00:00:00Z") -> ChatMessage {
    ChatMessage(id: id, sender: "Pat", timestamp: ts, content: content)
}

private func page(_ ids: [String], token: String?, ts: String = "2020-01-01T00:00:00Z") -> MessagesResponse {
    MessagesResponse(ok: true, chat_id: "c", messages: ids.map { msg($0, ts: ts) }, page_token: token)
}

@MainActor
final class HistoryLoadTests: XCTestCase {
    private func store(_ runner: ScriptedRunner, cache: MessageHistoryCache? = .memoryOnly()) -> ConversationStore {
        let s = ConversationStore()
        s.coreRunner = runner
        s.historyCache = cache
        return s
    }

    private func settle(_ s: ConversationStore, _ extra: (() -> Bool)? = nil) async {
        let settled = await TestWait.until(interval: 0.005) {
            !s.loading && !s.refreshing && !s.loadingMore && (extra?() ?? true)
        }
        if !settled { XCTFail("store never settled") }
    }

    // MARK: open

    func testCachedOpenPaintsInstantlyThenMergesNewestPageOnly() async {
        let cache = MessageHistoryCache.memoryOnly()
        cache.store(chatID: "c", messages: [msg("m1"), msg("m2"), msg("m3", "old")], pageToken: "https://x/conversations/c?tokC")
        let runner = ScriptedRunner([.success(MessagesResponse(
            ok: true, chat_id: "c", messages: [msg("m3", "edited"), msg("m4")], page_token: "https://x/conversations/c?tokF"))])
        let s = store(runner, cache: cache)
        s.open(chatID: "c")
        // Painted synchronously: no loading pane, refresh runs behind.
        XCTAssertEqual(s.messages.map(\.id), ["m1", "m2", "m3"])
        XCTAssertFalse(s.loading)
        XCTAssertTrue(s.didLoad)
        XCTAssertTrue(s.refreshing)
        await settle(s)
        XCTAssertEqual(s.messages.map(\.id), ["m1", "m2", "m3", "m4"])
        XCTAssertEqual(s.messages[2].content, "edited")
        XCTAssertEqual(runner.pageCalls, 1, "cached open fetches the newest page only")
        XCTAssertEqual(s.pageToken, "https://x/conversations/c?tokC", "snapshot cursor continues before cached oldest")
        XCTAssertEqual(cache.load(chatID: "c")?.messages.map(\.id), ["m1", "m2", "m3", "m4"])
    }

    func testCachedOpenWithGapReplacesSnapshot() async {
        let cache = MessageHistoryCache.memoryOnly()
        cache.store(chatID: "c", messages: [msg("m1"), msg("m2")], pageToken: "tokC")
        let s = store(ScriptedRunner([.success(page(["m9", "m10"], token: "tokF"))]), cache: cache)
        s.open(chatID: "c")
        await settle(s)
        XCTAssertEqual(s.messages.map(\.id), ["m9", "m10"])
        XCTAssertEqual(s.pageToken, "tokF")
    }

    func testCachedOpenFailureKeepsSnapshotQuietly() async {
        let cache = MessageHistoryCache.memoryOnly()
        cache.store(chatID: "c", messages: [msg("m1")], pageToken: nil)
        let s = store(ScriptedRunner([.failure(ScriptedRunner.Fail())]), cache: cache)
        s.open(chatID: "c")
        await settle(s)
        XCTAssertEqual(s.messages.map(\.id), ["m1"])
        XCTAssertNil(s.error)
        XCTAssertNotNil(s.refreshError)
    }

    func testUncachedOpenStopsAtPageCapNotFullHistory() async {
        // Recent stamps: the 72h window is never covered, so only the
        // page cap stops the chain.
        let now = ISO8601DateFormatter().string(from: Date())
        let runner = ScriptedRunner([
            .success(page(["p1a", "p1b"], token: "t1", ts: now)),
            .success(page(["p2a", "p2b"], token: "t2", ts: now)),
            .success(page(["p3a", "p3b"], token: "t3", ts: now)),
        ])
        let s = store(runner)
        s.open(chatID: "c")
        XCTAssertTrue(s.loading)
        XCTAssertTrue(s.messages.isEmpty)
        await settle(s)
        XCTAssertEqual(runner.pageCalls, ConversationStore.openMaxPages)
        XCTAssertEqual(s.messages.map(\.id), ["p2a", "p2b", "p1a", "p1b"])
        XCTAssertEqual(s.pageToken, "t2")
        XCTAssertTrue(s.canLoadMore)
    }

    func testCachedSeekHitArmsJumpWithoutPaging() async {
        let cache = MessageHistoryCache.memoryOnly()
        cache.store(chatID: "c", messages: [msg("old"), msg("m1")], pageToken: "tokC")
        let runner = ScriptedRunner([.success(page(["m1", "m2"], token: "tokF"))])
        let s = store(runner, cache: cache)
        s.open(chatID: "c", seekMessageID: "old")
        XCTAssertEqual(s.jumpTargetID, "old")
        await settle(s)
        XCTAssertEqual(runner.pageCalls, 1)
    }

    // MARK: lazy older pages

    func testLoadMorePrependsUntilEndOfHistory() async {
        let runner = ScriptedRunner([
            .success(page(["m3", "m4"], token: "t1")),
            .success(MessagesResponse(ok: true, chat_id: "c",
                                      messages: [msg("m1", ts: "2019-12-30T00:00:00Z"), msg("m2", ts: "2019-12-30T00:00:00Z")],
                                      page_token: nil)),
        ])
        let s = store(runner)
        s.open(chatID: "c")
        await settle(s)
        XCTAssertTrue(s.canLoadMore)
        s.loadMore()
        XCTAssertTrue(s.loadingMore)
        await settle(s)
        XCTAssertEqual(s.messages.map(\.id), ["m1", "m2", "m3", "m4"])
        XCTAssertNil(s.pageToken)
        XCTAssertFalse(s.canLoadMore, "end of history stops paging")
    }

    func testStaleSnapshotCursorFallsBackToFreshCursorOnce() async {
        let cache = MessageHistoryCache.memoryOnly()
        cache.store(chatID: "c", messages: [msg("m2"), msg("m3")], pageToken: "stale")
        let runner = ScriptedRunner([
            .success(page(["m3", "m4"], token: "fresh")),
            .failure(ScriptedRunner.Fail()), // stale cursor
            .success(MessagesResponse(ok: true, chat_id: "c",
                                      messages: [msg("m1", ts: "2019-12-30T00:00:00Z"), msg("m2")], page_token: nil)),
        ])
        let s = store(runner, cache: cache)
        s.open(chatID: "c")
        await settle(s)
        s.loadMore()
        await settle(s)
        XCTAssertNil(s.error)
        XCTAssertEqual(s.messages.map(\.id), ["m1", "m2", "m3", "m4"])
    }

    func testSwitchChatDropsInFlightOlderPage() async {
        let runner = ScriptedRunner(delay: 0.05, generate: true)
        let s = store(runner)
        s.open(chatID: "a")
        await settle(s)
        s.loadMore()
        XCTAssertTrue(s.loadingMore)
        s.open(chatID: "b") // leave mid-fetch
        XCTAssertFalse(s.loadingMore)
        await settle(s)
        // Let a's page land (dropped): wait until every page call has handed
        // its result back, then drain the main-actor hops that apply it.
        let landed = await TestWait.until { runner.finishedCalls == runner.pageCalls }
        XCTAssertTrue(landed, "a's page never returned")
        for _ in 0 ..< 200 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 200_000_000) // negative window: a stale page must NOT land; yields alone are microseconds
        let prefixes = Set(s.messages.map { $0.id.split(separator: "-")[0] })
        XCTAssertEqual(prefixes.count, 1, "only b's page, never a's older page: \(s.messages.map(\.id))")
        XCTAssertEqual(s.chatID, "b")
    }

    // MARK: pure merge + snapshot store

    func testMergedFreshKeepsPendingAndFlagsGap() {
        let cached = [msg("m1"), msg("m2"), msg("pending-1")]
        let hit = ConversationStore.mergedFresh([msg("m2", "e"), msg("m3")], into: cached)
        XCTAssertTrue(hit.contiguous)
        XCTAssertEqual(hit.messages.map(\.id), ["m1", "m2", "m3", "pending-1"])
        let gap = ConversationStore.mergedFresh([msg("m8"), msg("m9")], into: cached)
        XCTAssertFalse(gap.contiguous)
        XCTAssertEqual(gap.messages.map(\.id), ["m8", "m9", "pending-1"])
        let empty = ConversationStore.mergedFresh([], into: cached)
        XCTAssertTrue(empty.contiguous)
        XCTAssertEqual(empty.messages, cached)
    }

    func testDiskSnapshotRoundTripsAndTrimsCursor() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("histload-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = MessageHistoryCache(directory: dir)
        a.store(chatID: "19:x@thread.v2", messages: [msg("m1"), msg("m2")], pageToken: "tok")
        a.flush()
        let b = MessageHistoryCache(directory: dir)
        let e = try XCTUnwrap(b.load(chatID: "19:x@thread.v2"))
        XCTAssertEqual(e.messages.map(\.id), ["m1", "m2"])
        XCTAssertEqual(e.pageToken, "tok")
        XCTAssertFalse(e.endOfHistory)
        let trimmed = MessageHistoryCache.diskEntry(e, cap: 1)
        XCTAssertEqual(trimmed.messages.map(\.id), ["m2"])
        XCTAssertNil(trimmed.pageToken)
        XCTAssertFalse(trimmed.endOfHistory, "trimmed copy is not end of history")
        // review-misc4 group 2: a negative cap clamps at zero instead
        // of trimming through `suffix(-n)`.
        let zeroed = MessageHistoryCache.diskEntry(e, cap: -5)
        XCTAssertTrue(zeroed.messages.isEmpty)
        XCTAssertNil(zeroed.pageToken)
        XCTAssertNotEqual(MessageHistoryCache.fileName(for: "19:a@thread.v2"),
                          MessageHistoryCache.fileName(for: "19_a@thread.v2"))
        b.removeAll()
        b.flush()
        XCTAssertNil(MessageHistoryCache(directory: dir).load(chatID: "19:x@thread.v2"))
    }

    // MARK: D5 (review-del2) — arrival journal, bounded empty poll, one generation

    /// D5: arrivals that land while the uncached GET is in flight (a
    /// realtime row, a text-only edit for a page row, an optimistic send)
    /// survive the fresh-page merge instead of being overwritten.
    func testUncachedOpenReplaysGetWindowArrivals() async {
        let runner = FirstCallGateRunner()
        runner.pages = [page(["m1", "m2"], token: nil)]
        let s = ConversationStore()
        s.coreRunner = runner
        s.attachLiveForTesting(chatID: "c", messages: [], ownName: "Me")
        s.sendTransport = SendTransport(
            post: { _ in throw URLError(.timedOut) },
            find: { _, _ in nil })
        s.open(chatID: "c") // same chat: on-screen rows seed the journal
        XCTAssertTrue(s.loading)
        // Arrivals during the GET (the gate is still parked).
        s.ingest(realtime: RealtimeMessage(
            chatID: "c", msgId: "live", sender: "Al", text: "hi",
            time: "2026-01-01T00:00:00Z", isEdit: false, clientMessageID: nil))
        s.ingestEdited(id: "m1", content: "m1-edited")
        s.send(text: "opti")
        let pendingID = s.messages.first(where: { $0.id.hasPrefix("pending-") })?.id
        XCTAssertNotNil(pendingID, "optimistic bubble must be on screen pre-merge")
        runner.gate.signal()
        await settle(s, { s.messages.count == 4 })
        XCTAssertEqual(s.messages.map(\.id).sorted(), (["live", "m1", "m2"] + [pendingID!]).sorted())
        XCTAssertEqual(s.messages.first(where: { $0.id == "m1" })?.content, "m1-edited")
        XCTAssertTrue(s.failedIDs.contains(pendingID!))
    }

    /// D5: an empty chat that missed its first push is re-polled quietly
    /// only up to the bound — then quiet polls stop (loud refresh / open
    /// retry still refills when the server has rows).
    func testQuietEmptyPollIsBoundedAndLoudStillRefills() async {
        let runner = ScriptedRunner([], delay: 0.01)
        let s = ConversationStore()
        s.coreRunner = runner
        s.attachLiveForTesting(chatID: "c", messages: [], ownName: "Me")
        for _ in 0..<5 {
            s.refresh(quiet: true)
            // Generous drain (the poll is a 10 ms scripted page): a skip
            // from overlap fails the count below loudly instead of hanging.
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertEqual(runner.pageCalls, ConversationStore.maxEmptyQuietPolls)
        let before = runner.pageCalls
        s.refresh() // loud on an empty chat re-opens and polls again
        let done = await TestWait.until { runner.finishedCalls > before }
        XCTAssertTrue(done, "loud refresh never polled")
        XCTAssertGreaterThan(runner.pageCalls, before)
    }

    /// D5: one generation rule — an older quiet poll that lands after a
    /// newer loud refresh started must not overwrite the loud result.
    func testOlderQuietPollNeverOverwritesNewerLoudRefresh() async {
        let runner = FirstCallGateRunner()
        // Call 1 (quiet) parks on the gate; call 2 (loud) pops first.
        runner.pages = [page(["fresh"], token: nil), page(["late"], token: nil)]
        let s = ConversationStore()
        s.coreRunner = runner
        s.attachLiveForTesting(chatID: "c", messages: [msg("base")], ownName: "Me")
        s.refresh(quiet: true) // parks on the gate
        s.refresh() // loud: lands first
        let loud = await TestWait.until { s.messages.map(\.id) == ["base", "fresh"] }
        XCTAssertTrue(loud, "loud refresh never landed: \(s.messages.map(\.id))")
        runner.gate.signal() // the older quiet poll lands late
        let quiet = await TestWait.until { runner.done == 2 }
        XCTAssertTrue(quiet, "quiet poll never returned")
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(s.messages.map(\.id), ["base", "fresh"])
    }

    // MARK: timing (fixture; printed for the lane report)

    func testTimingCachedFirstContentVsFresh() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("histload-t-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = (0..<500).map { msg("m\($0)", String(repeating: "word ", count: 30)) }
        let seed = MessageHistoryCache(directory: dir)
        seed.store(chatID: "c", messages: rows, pageToken: "tok")
        seed.flush()
        // Cold disk load (new instance) + a 300 ms simulated network page.
        let runner = ScriptedRunner([.success(MessagesResponse(
            ok: true, chat_id: "c", messages: Array(rows.suffix(49)) + [msg("new")], page_token: "fresh"))],
            delay: 0.3)
        let s = store(runner, cache: MessageHistoryCache(directory: dir))
        let t0 = Date()
        let cpu0 = TestWait.cpuSeconds()
        s.open(chatID: "c")
        let first = Date().timeIntervalSince(t0) * 1000
        let cpuFirst = TestWait.cpuSeconds() - cpu0
        XCTAssertEqual(s.messages.count, 500)
        await settle(s)
        let fresh = Date().timeIntervalSince(t0) * 1000
        XCTAssertEqual(s.messages.last?.id, "new")
        print(String(format: "HISTLOAD timing: first-content(cached,500 msgs cold disk)=%.1fms fresh(300ms net)=%.1fms", first, fresh))
        // CPU time, not wall: the cached first paint must not be CPU-heavy;
        // wall counts scheduler queueing under load.
        XCTAssertLessThan(cpuFirst * 1000, 250)
    }
}
