// LocalSearchTests.swift — d2-archive lane: offline index/query/persist.
import XCTest

@testable import OstMacCore

@MainActor
final class LocalSearchTests: XCTestCase {
    static func msg(_ id: String, _ sender: String, _ ts: String, _ content: String) -> ChatMessage {
        ChatMessage(id: id, sender: sender, timestamp: ts, content: content)
    }

    static func seedMessages() -> [ChatMessage] {
        [
            msg("1001", "Megan Harper", "2026-09-20T09:12:00Z",
                "Shipping the release candidate on Friday morning"),
            msg("1002", "Tom Becker", "2026-09-20T09:13:00Z",
                "Can someone approve the pull request for shipping"),
            msg("1003", "Paige Sutton", "2026-09-21T10:00:00Z",
                "The quarterly planning document needs signatures"),
            msg("1004", "Sam Whitfield", "2026-09-22T11:30:00Z",
                "Shipping lane delays may push the Friday deploy"),
            msg("1005", "Elena Novak", "2026-09-22T12:00:00Z",
                "Reminder that expense reports are due this Friday"),
        ]
    }

    func tmpURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("d2-\(name)-\(UInt32.random(in: 0 ... .max)).omix")
    }

    // MARK: - Basics

    func testEmptyIndex() async {
        let store = LocalSearchStore()
        XCTAssertEqual(store.docCount, 0)
        await store.search(query: "ship")
        XCTAssertTrue(store.hits.isEmpty)
        XCTAssertEqual(store.total, 0)
        XCTAssertFalse(store.more)
        XCTAssertNil(store.nextFrom)
    }

    func testBlankQueryClears() async {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: Self.seedMessages())
        await store.search(query: "ship")
        XCTAssertFalse(store.hits.isEmpty)
        await store.search(query: "   ")
        XCTAssertTrue(store.hits.isEmpty)
        XCTAssertNil(store.total)
        XCTAssertEqual(store.lastQuery, "")
    }

    // MARK: - Matching

    func testPrefixMatch() async {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: Self.seedMessages())
        await store.search(query: "ship") // prefix of "shipping" + exact "ship"? none exact
        let ids = Set(store.hits.map(\.messageID))
        XCTAssertEqual(ids, ["1001", "1002", "1004"])
        XCTAssertEqual(store.total, 3)
    }

    func testMultiTermAND() async {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: Self.seedMessages())
        await store.search(query: "shipping friday")
        let ids = Set(store.hits.map(\.messageID))
        XCTAssertEqual(ids, ["1001", "1004"]) // both terms present
        await store.search(query: "shipping signatures")
        XCTAssertTrue(store.hits.isEmpty) // no doc has both
        XCTAssertEqual(store.total, 0)
    }

    func testSenderMatches() async {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: Self.seedMessages())
        await store.search(query: "paige")
        XCTAssertEqual(store.hits.map(\.messageID), ["1003"])
    }

    func testRankingExactBeatsPrefix() async {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: [
            Self.msg("2001", "Marcus Reed", "2026-09-20T08:00:00Z", "the shipping manifest arrived"),
            Self.msg("2002", "Hannah Calloway", "2026-09-19T08:00:00Z", "we will ship it today"),
        ])
        await store.search(query: "ship")
        // 2002 has the exact token "ship"; 2001 only the prefix "shipping".
        XCTAssertEqual(store.hits.map(\.messageID), ["2002", "2001"])
    }

    func testRankingNewestFirstOnTie() async {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: [
            Self.msg("3001", "David Bennett", "2026-09-18T08:00:00Z", "deploy friday"),
            Self.msg("3002", "Laura Sloan", "2026-09-22T08:00:00Z", "deploy friday"),
        ])
        await store.search(query: "deploy")
        XCTAssertEqual(store.hits.map(\.messageID), ["3002", "3001"])
    }

    // MARK: - Paging (MessageSearchStore shape)

    func testPaging() async {
        let store = LocalSearchStore()
        var msgs: [ChatMessage] = []
        for i in 0 ..< 60 {
            msgs.append(Self.msg(
                "\(4000 + i)", "James Mercer",
                String(format: "2026-09-%02dT08:00:00Z", 1 + (i % 22)),
                "weekly sync notes number \(i) for the team"))
        }
        store.index(chatID: "c1", messages: msgs)
        await store.search(query: "sync")
        XCTAssertEqual(store.total, 60)
        XCTAssertEqual(store.hits.count, 25)
        XCTAssertTrue(store.more)
        XCTAssertNotNil(store.nextFrom)
        XCTAssertTrue(store.canLoadMore)
        await store.loadMore()
        XCTAssertEqual(store.hits.count, 50)
        XCTAssertTrue(store.more)
        await store.loadMore()
        XCTAssertEqual(store.hits.count, 60)
        XCTAssertFalse(store.more)
        XCTAssertFalse(store.canLoadMore)
        // Ids unique across windows (merged, deduped).
        XCTAssertEqual(Set(store.hits.map(\.id)).count, 60)
    }

    func testRetryAndClear() async {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: Self.seedMessages())
        await store.search(query: "friday")
        XCTAssertEqual(store.total, 3)
        store.clear()
        XCTAssertTrue(store.hits.isEmpty)
        XCTAssertNil(store.total)
        XCTAssertEqual(store.lastQuery, "")
        XCTAssertEqual(store.docCount, 5) // clear drops the query, not the index
        await store.search(query: "friday")
        store.retry()
        // Retry re-runs; allow the Task a moment (local, instant).
        await TestWait.until(interval: 0.001) { store.lastQuery == "friday" }
        XCTAssertEqual(store.lastQuery, "friday")
    }

    // MARK: - Archived + live

    func testArchivedPlusLive() async throws {
        let archived = Array(Self.seedMessages().prefix(3))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("d2-archlive-\(UInt32.random(in: 0 ... .max)).omar")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export(archived, to: url)
        let (decoded, _) = try ArchiveStore.load(from: url)
        let store = LocalSearchStore()
        store.index(chatID: "archived-thread", messages: decoded)
        store.index(chatID: "live-thread", messages: Array(Self.seedMessages().suffix(2)))
        await store.search(query: "friday")
        let chats = Set(store.hits.map(\.chatID))
        XCTAssertEqual(chats, ["archived-thread", "live-thread"])
        XCTAssertEqual(store.total, 3)
    }

    // MARK: - Persistence

    func testPersistenceRoundTrip() async throws {
        let url = tmpURL("persist")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = LocalSearchStore()
        store.index(chatID: "c1", teamID: "t1", messages: Self.seedMessages())
        await store.search(query: "ship")
        let before = store.hits
        try await store.save(to: url)
        // New instance, same query → same hits (acceptance 6).
        let reopened = LocalSearchStore()
        try await reopened.load(from: url)
        XCTAssertEqual(reopened.docCount, 5)
        await reopened.search(query: "ship")
        XCTAssertEqual(reopened.hits, before)
        XCTAssertEqual(reopened.total, 3)
        // Team id survives the round-trip.
        XCTAssertEqual(reopened.hits.first?.teamID, "t1")
    }

    func testPersistenceBadMagic() async {
        let url = tmpURL("badmagic")
        defer { try? FileManager.default.removeItem(at: url) }
        try! Data("XXXX0123456789abcdef".utf8).write(to: url)
        let store = LocalSearchStore()
        do {
            try await store.load(from: url)
            XCTFail("expected badMagic")
        } catch {
            XCTAssertEqual(error as? LocalSearchError, .badMagic)
        }
    }

    // MARK: - Offline (acceptance 5)

    func testOfflineByConstruction() async {
        // LocalSearchStore exposes no searcher/network seam: the query path
        // cannot call RustCore.search because there is no reference to it.
        // This test pins that seam shut — it must not grow a defaulted
        // network parameter — and proves results come from the local index.
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: Self.seedMessages())
        await store.search(query: "signatures")
        XCTAssertEqual(store.hits.map(\.messageID), ["1003"])
        XCTAssertEqual(store.total, 1)
        XCTAssertFalse(store.hits.isEmpty)
    }

    // MARK: - Wiring (gap-g6g7)

    func testQueryIsTimed() async {
        let store = LocalSearchStore()
        XCTAssertNil(store.lastQueryMs)
        store.index(chatID: "c1", messages: Self.seedMessages())
        let cpu0 = TestWait.cpuSeconds()
        await store.search(query: "ship")
        let cpuMs = (TestWait.cpuSeconds() - cpu0) * 1e3
        XCTAssertNotNil(store.lastQueryMs)
        // CPU time, not the store's wall-clock lastQueryMs (scheduler queueing under load).
        XCTAssertLessThan(cpuMs, 200)
    }

    func testRemoveDropsDocAndPrunesPostings() async {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: Self.seedMessages())
        XCTAssertEqual(store.docCount, 5)
        store.remove(chatID: "c1", messageID: "1003")
        XCTAssertEqual(store.docCount, 4)
        await store.search(query: "signatures") // only lived in 1003
        XCTAssertTrue(store.hits.isEmpty)
        // Unknown keys are a no-op.
        store.remove(chatID: "c1", messageID: "nope")
        XCTAssertEqual(store.docCount, 4)
    }

    func testReindexReplacesPostings() async {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: [
            Self.msg("1", "Megan Harper", "2026-09-20T09:00:00Z", "alpha draft"),
        ])
        store.index(chatID: "c1", messages: [
            Self.msg("1", "Megan Harper", "2026-09-20T09:00:00Z", "beta draft"),
        ])
        store.index(chatID: "c1", messages: [
            Self.msg("1", "Megan Harper", "2026-09-20T09:00:00Z", "beta draft"),
        ])
        XCTAssertEqual(store.docCount, 1)
        XCTAssertEqual(store.snapshotPostingCount(for: "draft"), 1)
        await store.search(query: "alpha") // stale word from the old body
        XCTAssertTrue(store.hits.isEmpty)
        XCTAssertEqual(store.snapshotPostingCount(for: "alpha"), 0)
        await store.search(query: "beta")
        XCTAssertEqual(store.hits.count, 1)
    }

    // msg-p5d: deleted tombstones never index — and a delete
    // arriving as a re-index unlinks the live doc it replaces.
    func testDeletedTombstonesNeverIndex() async {
        let store = LocalSearchStore()
        var gone = Self.msg("1001", "Megan Harper", "2026-09-20T09:12:00Z", "shipping manifest")
        gone.deleted = true
        store.index(chatID: "c1", messages: [gone])
        XCTAssertEqual(store.docCount, 0)
        await store.search(query: "shipping")
        XCTAssertTrue(store.hits.isEmpty)
        // Live doc first, tombstone re-index second: unlinked.
        store.index(chatID: "c1", messages: [
            Self.msg("1002", "Tom Becker", "2026-09-20T09:13:00Z", "shipping lane"),
        ])
        XCTAssertEqual(store.docCount, 1)
        var tomb = Self.msg("1002", "Tom Becker", "2026-09-20T09:13:00Z", "shipping lane")
        tomb.deleted = true
        store.index(chatID: "c1", messages: [tomb])
        XCTAssertEqual(store.docCount, 0)
        await store.search(query: "shipping")
        XCTAssertTrue(store.hits.isEmpty)
    }

    // msg-p5d: a missing account file resets the reused store to the
    // empty index (the previous account's docs must not survive).
    func testLoadDefaultMissingResetsToEmpty() async throws {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: Self.seedMessages())
        XCTAssertEqual(store.docCount, 5)
        try await store.loadDefault(for: "no-such-account-\(UUID().uuidString)")
        XCTAssertEqual(store.docCount, 0)
        XCTAssertTrue(store.hits.isEmpty)
        XCTAssertNil(store.total)
    }

    func testRemoveAllDropsIndexAndQuery() async {
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: Self.seedMessages())
        await store.search(query: "ship")
        XCTAssertFalse(store.hits.isEmpty)
        store.removeAll()
        XCTAssertEqual(store.docCount, 0)
        XCTAssertTrue(store.hits.isEmpty)
        XCTAssertEqual(store.lastQuery, "")
        await store.search(query: "ship")
        XCTAssertTrue(store.hits.isEmpty)
    }

    func testWeekScaleQueryUnder200ms() async {
        // G6 accept shape: a week's worth of threads indexed, one
        // query finds the old message within the 200ms budget.
        let store = LocalSearchStore()
        var msgs: [ChatMessage] = []
        for i in 0 ..< 2000 {
            msgs.append(Self.msg(
                "w\(i)", "Mate \(i % 40)",
                "2026-09-\(10 + (i % 12))T09:12:00Z",
                "weekly sync notes number \(i) about the deploy plan"))
        }
        msgs.append(Self.msg(
            "w-target", "Megan Harper", "2026-09-14T09:12:00Z",
            "last week we agreed the zebra migration ships monday"))
        store.index(chatID: "c-week", messages: msgs)
        XCTAssertEqual(store.docCount, 2001)
        let cpu0 = TestWait.cpuSeconds()
        await store.search(query: "zebra migration")
        let cpuMs = (TestWait.cpuSeconds() - cpu0) * 1e3
        XCTAssertEqual(store.hits.map(\.messageID), ["w-target"])
        XCTAssertNotNil(store.lastQueryMs)
        // CPU time, not the store's wall-clock lastQueryMs (scheduler queueing under load).
        XCTAssertLessThan(cpuMs, 200)
    }

    func testDefaultIndexURLNames() {
        let base = LocalSearchStore.defaultIndexURL()
        XCTAssertEqual(base?.lastPathComponent, "search-index.omix")
        XCTAssertTrue(base?.path.contains(AppIdentity.name) == true)
        let acct = LocalSearchStore.defaultIndexURL(for: "acct-1")
        // msg-b07 B13: digest-suffixed leaf (stable per id).
        let acctLeaf = acct?.lastPathComponent ?? ""
        XCTAssertTrue(acctLeaf.hasPrefix("search-index.acct-1-"))
        XCTAssertTrue(acctLeaf.hasSuffix(".omix"))
        XCTAssertFalse(acctLeaf.contains("/"))
        // Unsafe ids sanitize (no separators escape the leaf, reserved
        // names cannot survive).
        let evil = LocalSearchStore.defaultIndexURL(for: "../../x")
        let evilLeaf = evil?.lastPathComponent ?? ""
        XCTAssertTrue(evilLeaf.hasPrefix("search-index..._.._x-"))
        XCTAssertTrue(evilLeaf.hasSuffix(".omix"))
        XCTAssertFalse(evilLeaf.contains("/"))
        XCTAssertNotEqual(
            LocalSearchStore.defaultIndexURL(for: "a/b")?.lastPathComponent,
            LocalSearchStore.defaultIndexURL(for: "a_b")?.lastPathComponent)
    }

    /// Rebuild Index walks every stored chat (not just the open one),
    /// keeps live history/deletes that land mid-pass, and a cancelled
    /// pass leaves the live index untouched.
    func testRebuildWalksEveryCachedThread() async {
        let live = LocalSearchStore()
        live.index(chatID: "c1", messages: [Self.msg("m1", "Ann", "2026-01-01T00:00:00Z", "ship alpha")])
        live.index(chatID: "c2", teamID: "t", channelID: "ch",
                   messages: [Self.msg("m2", "Bob", "2026-01-02T00:00:00Z", "ship beta"),
                              Self.msg("m3", "Bob", "2026-01-03T00:00:00Z", "gamma")])
        let threads = live.cachedThreads()
        XCTAssertEqual(threads.map(\.chatID), ["c1", "c2"])
        XCTAssertEqual(threads[1].channelID, "ch")

        let run = SearchIndexRebuild()
        var rebuilt: LocalSearchStore?
        run.start(threads: threads) { fresh in rebuilt = fresh; return .finished(docs: fresh.docCount) }
        XCTAssertEqual(run.progress, .init(done: 0, total: 2))
        run.noteRemoved(chatID: "c2", messageID: "m3")
        run.noteIndexed(chatID: "c3", messages: [Self.msg("m4", "Cy", "2026-01-04T00:00:00Z", "ship delta")])
        await run.wait()
        XCTAssertNil(run.progress)
        XCTAssertEqual(run.outcome, .finished(docs: 3))
        guard let rebuilt else { return XCTFail("no rebuilt store") }
        await rebuilt.search(query: "ship")
        XCTAssertEqual(rebuilt.total, 3)

        run.start(threads: threads) { _ in XCTFail("cancelled pass finished"); return .cancelled }
        run.cancel()
        await run.wait()
        XCTAssertEqual(run.outcome, .cancelled)
        XCTAssertEqual(live.docCount, 3, "control: live index untouched")
    }

    // MARK: misc3 P2-6: window-preserving reruns, own-terms unlink, dirty flush

    func testRerunPreservesLoadedWindow() async {
        // Indexing into an active query must not yank page 3 back to
        // page 1: the loaded window is restored after the re-run.
        let store = LocalSearchStore()
        var msgs: [ChatMessage] = []
        for i in 0 ..< 60 {
            msgs.append(Self.msg(
                "\(4000 + i)", "James Mercer",
                String(format: "2026-09-%02dT08:00:00Z", 1 + (i % 22)),
                "weekly sync notes number \(i) for the team"))
        }
        store.index(chatID: "c1", messages: msgs)
        await store.search(query: "sync")
        XCTAssertEqual(store.total, 60)
        await store.loadMore()
        XCTAssertEqual(store.hits.count, 50)
        store.index(chatID: "c1", messages: [
            Self.msg("9999", "James Mercer", "2026-09-30T08:00:00Z", "one more sync note")])
        XCTAssertEqual(store.total, 61)
        XCTAssertEqual(store.hits.count, 50, "a delta re-run preserves the loaded window")
        XCTAssertTrue(store.more)
        await store.loadMore()
        XCTAssertEqual(store.hits.count, 61)
        XCTAssertFalse(store.more)
        XCTAssertEqual(Set(store.hits.map(\.id)).count, 61)
    }

    func testRemoveUnlinksOnlyItsTerms() async {
        // Single-doc delete unlinks the doc's own terms (never a full
        // postings walk): emptied postings prune and prefix search
        // drops the removed token while keeping shared ones.
        let store = LocalSearchStore()
        store.index(chatID: "c1", messages: [
            Self.msg("1", "Ann", "2026-01-01T00:00:00Z", "alpha bravo"),
            Self.msg("2", "Bob", "2026-01-02T00:00:00Z", "alpha charlie"),
        ])
        XCTAssertEqual(store.snapshotPostingCount(for: "bravo"), 1)
        store.remove(chatID: "c1", messageID: "1")
        XCTAssertEqual(store.docCount, 1)
        XCTAssertEqual(store.snapshotPostingCount(for: "bravo"), 0)
        XCTAssertEqual(store.snapshotPostingCount(for: "alpha"), 1)
        await store.search(query: "br")
        XCTAssertTrue(store.hits.isEmpty)
        await store.search(query: "alpha")
        XCTAssertEqual(store.hits.count, 1)
    }

    func testDirtyBitAndFlush() async throws {
        // Mutations mark the snapshot dirty; the exit flush persists
        // and clears it (clean snapshots never pay for an encode).
        let url = tmpURL("flush")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = LocalSearchStore()
        XCTAssertFalse(store.hasUnsavedChanges)
        store.index(chatID: "c1", messages: [
            Self.msg("1", "Ann", "2026-01-01T00:00:00Z", "hello")])
        XCTAssertTrue(store.hasUnsavedChanges)
        try store.flush(to: url)
        XCTAssertFalse(store.hasUnsavedChanges)
        let reopened = LocalSearchStore()
        try await reopened.load(from: url)
        XCTAssertEqual(reopened.docCount, 1)
        XCTAssertFalse(reopened.hasUnsavedChanges)
    }
}
