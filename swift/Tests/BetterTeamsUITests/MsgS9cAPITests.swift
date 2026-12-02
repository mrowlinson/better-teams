// MsgS9cAPITests.swift — lane msg-s9c: new-API regression pins
// (fail pre-fix at build, pass post-fix).
import Foundation
import XCTest

@testable import BetterTeamsUI
@testable import OstMacCore

@MainActor
final class MsgS9cAPITests: XCTestCase {
    private static func settle(_ ready: @MainActor @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while await MainActor.run(resultType: Bool.self, body: ready) == false, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: - F1: page-keyed drafts + scope binding

    func testDraftTrackerRetainsToSuccess() {
        var t = NotesDraftTracker()
        XCTAssertNil(t.submit(pageID: "p1", selectedPageID: "p1", appending: false)) // blank
        t.edit(pageID: "p1", text: "hello")
        XCTAssertEqual(t.submit(pageID: "p1", selectedPageID: "p1", appending: false), "hello")
        t.noteAppendSettled(appending: false, error: nil, selectedPageID: "p1")
        XCTAssertEqual(t.draft(for: "p1"), "")
    }

    func testDraftTrackerKeepsRejectedText() {
        var t = NotesDraftTracker()
        t.edit(pageID: "p1", text: "again")
        XCTAssertEqual(t.submit(pageID: "p1", selectedPageID: "p1", appending: false), "again")
        // Failed write: the draft stays for retry.
        t.noteAppendSettled(appending: false, error: "boom", selectedPageID: "p1")
        XCTAssertEqual(t.draft(for: "p1"), "again")
        // Scope moved: the dropped write clears nothing.
        _ = t.submit(pageID: "p1", selectedPageID: "p1", appending: false)
        t.noteSelectionChanged()
        t.noteAppendSettled(appending: false, error: nil, selectedPageID: "p2")
        XCTAssertEqual(t.draft(for: "p1"), "again")
        // A submit for a non-selected page is refused outright.
        XCTAssertNil(t.submit(pageID: "p1", selectedPageID: "p2", appending: false))
        XCTAssertNil(t.submit(pageID: "p1", selectedPageID: "p1", appending: true))
    }

    func testDraftTrackerIsolationAndFlightText() {
        var t = NotesDraftTracker()
        t.edit(pageID: "a", text: "A")
        t.edit(pageID: "b", text: "B")
        XCTAssertEqual(t.draft(for: "a"), "A")
        XCTAssertEqual(t.draft(for: "b"), "B")
        // Text typed while a write runs survives that write's success.
        _ = t.submit(pageID: "b", selectedPageID: "b", appending: false)
        t.edit(pageID: "b", text: "B2")
        t.noteAppendSettled(appending: false, error: nil, selectedPageID: "b")
        XCTAssertEqual(t.draft(for: "b"), "B2")
        XCTAssertEqual(t.draft(for: "a"), "A")
    }

    func testNotesScopeGroupID() {
        XCTAssertEqual(
            NotesTab.groupID(for: .channel(team: "T1", channel: "C1"),
                             teamIDForChannel: { _ in nil }), "T1")
        XCTAssertEqual(
            NotesTab.groupID(for: .conversation("19:ch@thread.tacv2"),
                             teamIDForChannel: { $0 == "19:ch@thread.tacv2" ? "T9" : nil }), "T9")
        XCTAssertNil(
            NotesTab.groupID(for: .conversation("19:one@unq.gbl.spaces"),
                             teamIDForChannel: { _ in nil }))
    }

    // MARK: - F2: unambiguous fallback

    private static func namedRecap(_ id: String, _ name: String) -> Recap {
        Recap(id: id, title: name,
              recording: RecordingItem(id: id, name: name + ".mp4"),
              transcript: nil, date: nil)
    }

    func testUniqueRecapDeclinesAmbiguous() {
        let two = [Self.namedRecap("r1", "Sync"), Self.namedRecap("r2", "Sync")]
        XCTAssertNil(ChatRecapMatch.uniqueRecap(forChatNamed: "Sync", in: two))
        XCTAssertNil(ChatRecapMatch.uniqueRecap(forChatNamed: "", in: two))
        let one = [Self.namedRecap("r1", "Sync")]
        XCTAssertEqual(ChatRecapMatch.uniqueRecap(forChatNamed: "Sync", in: one)?.id, "r1")
    }

    // MARK: - F3: sanitized local-only rendering

    func testSanitizeDropsRemoteAndActiveContent() {
        let clean = NotesRender.sanitized(html:
            #"<h1>T</h1><p>Hi</p><img src="https://evil.example/x.png">"# +
            #"<script>alert(1)</script><a href="https://example.invalid/d" onclick="x()">Doc</a>"# +
            #"<style>p{color:red}</style><iframe src="https://evil.example/f"></iframe>"#)
        XCTAssertTrue(clean.contains("<h1>T</h1>"))
        XCTAssertTrue(clean.contains("<p>Hi</p>"))
        XCTAssertTrue(clean.contains("https://example.invalid/d"))
        XCTAssertFalse(clean.contains("<img"))
        XCTAssertFalse(clean.contains("alert(1)"))
        XCTAssertFalse(clean.contains("onclick"))
        XCTAssertFalse(clean.contains("<iframe"))
        XCTAssertFalse(clean.contains("<style"))
    }

    func testCacheKeyIsShortAndStable() {
        let big = String(repeating: "x", count: 10_000)
        let k1 = NotesRender.cacheKey(title: "T", html: big, scale: 1)
        XCTAssertLessThan(k1.count, 200)
        XCTAssertEqual(k1, NotesRender.cacheKey(title: "T", html: big, scale: 1))
        XCTAssertNotEqual(k1, NotesRender.cacheKey(title: "T", html: big + "y", scale: 1))
    }

    // MARK: - F4: memoized rows

    func testMemoRecomputesOnInputChange() {
        RecapListMemo.resetForTests()
        let rec = RecordingItem(id: "r1", name: "Sync.mp4")
        let tr = TranscriptItem(id: "t1", name: "Sync.vtt")
        let a = RecapListMemo.rows(recordings: [rec], transcripts: [tr], chats: [])
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(a.first?.transcript?.id, "t1")
        let b = RecapListMemo.rows(recordings: [rec], transcripts: [tr], chats: [])
        XCTAssertEqual(a.map(\.id), b.map(\.id))
        let c = RecapListMemo.rows(recordings: [], transcripts: [], chats: [])
        XCTAssertTrue(c.isEmpty)
        RecapListMemo.resetForTests()
    }

    // MARK: - F6: lifecycle + query ownership

    func testStorePhase() {
        XCTAssertEqual(AppStoreModel.phase(loading: true, error: nil, hasRows: false), .loading)
        XCTAssertEqual(AppStoreModel.phase(loading: true, error: "x", hasRows: false), .loading)
        XCTAssertEqual(AppStoreModel.phase(loading: false, error: "x", hasRows: false), .error)
        XCTAssertEqual(AppStoreModel.phase(loading: false, error: nil, hasRows: false), .empty)
        XCTAssertEqual(AppStoreModel.phase(loading: false, error: nil, hasRows: true), .content)
        XCTAssertEqual(AppStoreModel.phase(loading: true, error: "x", hasRows: true), .content)
    }

    func testSearchOwnsQuery() {
        let store = AppStoreModel(accountKey: "msg-s9c-live")
        store.search("  Boards  ")
        XCTAssertEqual(store.query, "  Boards  ")
        XCTAssertNotNil(store.searchResults)
        store.search("   ")
        XCTAssertEqual(store.query, "")
        XCTAssertNil(store.searchResults)
    }

    // MARK: - F7: tracker, scoped errors, reconciliation, retryable teams

    func testTeamAppsTracker() {
        var t = TeamAppsTracker()
        XCTAssertEqual(t.missing(teamID: "T1", tabAppIDs: ["A", "a", "B"], known: ["b"]),
                       ["A"])
        t.noteAnswered(teamID: "t1", ids: ["A"])
        XCTAssertEqual(t.missing(teamID: "T1", tabAppIDs: ["A", "C"], known: []),
                       ["C"])
        // Other teams unaffected; later IDs requested.
        XCTAssertEqual(t.missing(teamID: "T2", tabAppIDs: ["A"], known: []), ["A"])
    }

    private static func manifest(_ id: String, name: String) -> TeamsAppManifest {
        TeamsAppManifest(id: id, name: name, staticTabs: [])
    }

    func testInstallErrorScopedAndReconciled() async {
        let store = AppStoreModel(accountKey: "msg-s9c-live")
        let bad = Self.manifest("TA.Bad", name: "Bad")
        store.installService = { _, _ in .failure(CoreCallError.failed("denied")) }
        store.install(bad)
        await Self.settle { store.installError(for: "ta.bad") != nil }
        XCTAssertEqual(store.installError(for: "TA.BAD"), "denied")
        XCTAssertNil(store.installError(for: "ta.other"))
        XCTAssertFalse(store.installing.contains("TA.Bad"))
        // Success holds until the refreshed catalog confirms it.
        let other = Self.manifest("TA.Other", name: "Other")
        store.installService = { _, _ in .success(()) }
        store.install(other)
        await Self.settle { store.installing.contains("TA.Other") }
        store.setInstalled([other])
        XCTAssertFalse(store.installing.contains("TA.Other"))
        XCTAssertTrue(store.isInstalled("ta.other"))
    }

    func testEnsureTeamAppsRetriesFailures() async {
        let store = AppStoreModel(accountKey: "msg-s9c-live")
        var calls = 0
        let manifest = Self.manifest("app-x", name: "X")
        store.teamAppsService = { _, _, _ in
            calls += 1
            if calls == 1 { return .failure(CoreCallError.failed("down")) }
            return .success([manifest])
        }
        store.ensureTeamApps(teamID: "T1", tabAppIDs: ["app-x"])
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(store.teamApps.isEmpty, "a failed team stays unanswered")
        XCTAssertEqual(calls, 1)
        store.ensureTeamApps(teamID: "T1", tabAppIDs: ["app-x"])
        await Self.settle { !store.teamApps.isEmpty }
        XCTAssertEqual(calls, 2)
        // Answered stays answered; only the new ID refetches.
        store.ensureTeamApps(teamID: "T1", tabAppIDs: ["app-x", "app-y"])
        await Self.settle { calls == 3 }
        XCTAssertEqual(calls, 3)
    }

    // MARK: - F9: backed-off retries

    func testRetryDelayBacksOffAndCaps() {
        XCTAssertEqual(AppIconCache.retryDelay(failures: 1), 10)
        XCTAssertEqual(AppIconCache.retryDelay(failures: 2), 20)
        XCTAssertEqual(AppIconCache.retryDelay(failures: 100), 300)
    }

    func testFailedFetchBacksOffThenRetries() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msg-s9c-\(UUID().uuidString)", isDirectory: true)
        var now = Date()
        var fetches = 0
        let cache = AppIconCache(directory: dir, fetch: { _ in
            fetches += 1
            return nil
        })
        cache.now = { now }
        let url = URL(string: "https://example.invalid/missing.png")!
        await cache.load(url)
        XCTAssertEqual(fetches, 1)
        XCTAssertNil(cache.image(url))
        await cache.load(url)
        XCTAssertEqual(fetches, 1, "backoff suppresses the immediate retry")
        now = now.addingTimeInterval(AppIconCache.retryDelay(failures: 1) + 1)
        await cache.load(url)
        XCTAssertEqual(fetches, 2, "the retry fires after the backoff")
    }
}
