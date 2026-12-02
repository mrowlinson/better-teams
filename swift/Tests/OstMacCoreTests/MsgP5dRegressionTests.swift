// MsgP5dRegressionTests.swift — lane msg-p5d new-API coverage.
//
// Behavior fixes are tested in their area files (same entry points
// pre/post fix). This file covers the NEW APIs msg-p5d introduced,
// which have no pre-fix counterpart: per-account recents keys,
// write-side index limits, chunked rebuild commits, and scoped
// rebuild mirrors.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP5dRegressionTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "test-msg-p5d-\(UUID().uuidString)") ?? .standard
    }

    // MARK: - Per-account recents

    func testAccountKeysNamespaceDefaultKeepsLegacy() {
        XCTAssertEqual(
            SearchRecentsStore.recentsKey(for: AccountProfile.defaultID),
            SearchRecentsStore.recentsKey)
        XCTAssertEqual(
            SearchRecentsStore.scopeKey(for: AccountProfile.defaultID),
            SearchRecentsStore.scopeKey)
        XCTAssertNotEqual(
            SearchRecentsStore.recentsKey(for: "acct-1"),
            SearchRecentsStore.recentsKey(for: "acct-2"))
        XCTAssertTrue(
            SearchRecentsStore.recentsKey(for: "acct-1")
                .hasPrefix(SearchRecentsStore.recentsKey))
    }

    func testAccountsKeepSeparateRecents() {
        let d = freshDefaults()
        let a = SearchRecentsStore(defaults: d, accountID: "acct-a")
        let b = SearchRecentsStore(defaults: d, accountID: "acct-b")
        a.record("alpha query")
        XCTAssertEqual(a.recents, ["alpha query"])
        XCTAssertTrue(b.recents.isEmpty, "one profile's recents never surface in another's")
        b.record("beta query")
        let a2 = SearchRecentsStore(defaults: d, accountID: "acct-a")
        let b2 = SearchRecentsStore(defaults: d, accountID: "acct-b")
        XCTAssertEqual(a2.recents, ["alpha query"])
        XCTAssertEqual(b2.recents, ["beta query"])
    }

    // MARK: - Write-side index limits

    func testFramedDataRejectsOversizedSnapshots() throws {
        var snap = SearchSnapshot()
        snap.index(
            chatID: "c1",
            messages: [
                ChatMessage(
                    id: "m1", sender: "Ann",
                    timestamp: "2026-09-20T09:12:00Z",
                    content: String(repeating: "x", count: 10_000)),
            ])
        let tiny = SearchIndexLimits(maxFileBytes: 64, maxSnapshotBytes: 64)
        XCTAssertThrowsError(try LocalSearchStore.framedData(for: snap, limits: tiny))
        // Default limits still frame the same snapshot.
        XCTAssertNoThrow(try LocalSearchStore.framedData(for: snap))
    }

    // MARK: - Chunked rebuild + scoped mirrors

    private static func msg(_ id: Int, body: String) -> ChatMessage {
        ChatMessage(
            id: "m\(id)", sender: "Ann",
            timestamp: String(format: "2026-01-%02dT00:00:00Z", 1 + (id % 27)),
            content: body)
    }

    func testRebuildCommitsLargeThreadsInChunks() async {
        let msgs = (0 ..< 1300).map { Self.msg($0, body: "chunk indexed note \($0)") }
        let threads = [LocalSearchStore.CachedThread(
            chatID: "big", teamID: "t", channelID: "ch", messages: msgs)]
        let run = SearchIndexRebuild()
        run.start(threads: threads) { fresh in .finished(docs: fresh.docCount) }
        await run.wait()
        XCTAssertEqual(run.outcome, .finished(docs: 1300))
    }

    func testRebuildMirrorKeepsChannelScope() async {
        let threads = [LocalSearchStore.CachedThread(
            chatID: "c1", teamID: "t", channelID: "ch",
            messages: [Self.msg(1, body: "ship alpha")])]
        let run = SearchIndexRebuild()
        var rebuilt: LocalSearchStore?
        run.start(threads: threads) { fresh in
            rebuilt = fresh
            return .finished(docs: fresh.docCount)
        }
        run.noteIndexed(
            chatID: "c2", teamID: "t2", channelID: "ch2",
            messages: [Self.msg(2, body: "ship beta")])
        await run.wait()
        XCTAssertEqual(run.outcome, .finished(docs: 2))
        let byChat = Dictionary(
            uniqueKeysWithValues: (rebuilt?.cachedThreads() ?? []).map { ($0.chatID, $0) })
        XCTAssertEqual(byChat["c1"]?.channelID, "ch")
        XCTAssertEqual(byChat["c2"]?.teamID, "t2")
        XCTAssertEqual(byChat["c2"]?.channelID, "ch2")
    }
}
