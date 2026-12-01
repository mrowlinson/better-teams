// ReviewAcc2Tests — review-acc2 lane (A4/A5/A6): account-scope regression
// tests. Every test uses synthetic data only (no network, no keychain,
// no real defaults): MemoryDefaults / memoryOnly caches + gated mock
// fetchers. Each test fails on the unfixed code (missing reset/guard
// API or stale rows published) and passes post-fix.
import AVKit
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewAcc2Tests: XCTestCase {
    /// Gated fetcher: signals when entered, blocks until released, so a
    /// test can switch accounts mid-flight deterministically.
    final class Gate: @unchecked Sendable {
        let started = XCTestExpectation(description: "fetch started")
        let release = DispatchSemaphore(value: 0)
        func enter() {
            started.fulfill()
            release.wait()
        }
    }

    func waitFor(_ what: String, _ cond: @escaping () -> Bool) async throws {
        if try await TestWait.untilThrowing({ cond() }) { return }
        XCTFail("timed out waiting for \(what)")
    }

    // MARK: - A4: activity re-keys per account

    func testActivityResetForAccountDropsOtherAccountRows() {
        let store = ActivityStore(defaults: MemoryDefaults(), key: "kA")
        store.adoptFeed([ActivityItem(kind: .mention, chatID: "a", at: 1)])
        XCTAssertEqual(store.items.map(\.chatID), ["a"])
        store.resetForAccount(key: "kB")
        XCTAssertTrue(store.items.isEmpty)
        store.adoptFeed([ActivityItem(kind: .mention, chatID: "b", at: 2)])
        XCTAssertEqual(store.items.map(\.chatID), ["b"])
        // Same-key reset keeps rows (per-account merge, not cross).
        store.resetForAccount(key: "kB")
        XCTAssertEqual(store.items.map(\.chatID), ["b"])
    }

    func testActivityKeyMigrationSafe() {
        XCTAssertEqual(ActivityStore.key(for: "default"), ActivityStore.defaultsKey)
        XCTAssertNotEqual(ActivityStore.key(for: "B"), ActivityStore.defaultsKey)
    }

    // MARK: - A4: NotesStore drops the previous account's notebooks

    func testNotesResetForAccountClearsEarlyReturn() async throws {
        let store = NotesStore(fetchers: NotesTests.mockFetchers())
        store.resetForAccount(accountID: "A")
        store.open(groupID: nil)
        try await waitFor("A notebooks") { !store.notebooks.isEmpty }
        // Switch: rows cleared, so open() must reload, never early-return
        // the previous account's personal notebooks.
        store.resetForAccount(accountID: "B")
        XCTAssertTrue(store.notebooks.isEmpty)
        store.open(groupID: nil)
        try await waitFor("B notebooks") { !store.notebooks.isEmpty }
    }

    // MARK: - A4: shared browse cache is per-account

    func testSharedResetForAccountDropsChatCache() async throws {
        var calls = 0
        let store = SharedFilesStore(list: { _, _ in
            calls += 1
            return SharedFilesResponse(ok: true, chat_id: "c1", files: [
                SharedFile(id: "f1", name: "a.txt", size: 1),
            ])
        })
        store.open(chatID: "c1")
        try await waitFor("rows") { !store.files.isEmpty }
        XCTAssertEqual(calls, 1)
        store.resetForAccount()
        XCTAssertNil(store.chatID)
        XCTAssertTrue(store.files.isEmpty)
        // Same chat reopened under the new account refetches (no stale A
        // rows served from the per-chat cache).
        store.open(chatID: "c1")
        try await waitFor("refetch") { calls == 2 }
    }

    // MARK: - A4: contacts re-key pins per account

    func testContactsResetForAccountRekeysPins() {
        let defaults = MemoryDefaults()
        let store = ContactsStore(defaults: defaults, pinKey: "pinsA")
        store.pin(TeamMember(id: "m1", displayName: "Ada", userId: "u1"))
        XCTAssertEqual(store.pinnedIDs.count, 1)
        store.resetForAccount(pinKey: "pinsB")
        XCTAssertTrue(store.pinnedIDs.isEmpty)
        XCTAssertTrue(store.results.isEmpty)
    }

    // MARK: - A4: Catch Up feedback dismissals are per-account

    func testCatchUpFeedbackResetForAccountRekeys() {
        let defaults = MemoryDefaults()
        let store = CatchUpFeedbackStore(
            defaults: defaults, key: CatchUpFeedbackStore.key(for: "A"))
        store.dismiss("thread-x", chatID: "c1")
        XCTAssertEqual(store.count, 1)
        store.resetForAccount(key: CatchUpFeedbackStore.key(for: "B"))
        XCTAssertEqual(store.count, 0)
        // B's dismissals land in B's namespace, A's stay intact.
        store.dismiss("thread-y", chatID: "c2")
        XCTAssertEqual(store.count, 1)
        store.resetForAccount(key: CatchUpFeedbackStore.key(for: "A"))
        XCTAssertEqual(store.count, 1)
        XCTAssertTrue(store.isHidden("thread-x", chatID: "c1"))
    }

    // MARK: - A5: pop-out registry reset

    func testPopOutResetForAccountDropsRegistry() {
        let pops = PopOutStore()
        pops.historyCache = .memoryOnly()
        XCTAssertTrue(pops.pop(chatID: "a"))
        pops.saveDraft("hello", for: "a")
        pops.close(chatID: "a") // closed but cached (re-pop restores)
        XCTAssertNotNil(pops.stores["a"])
        let fresh = MessageHistoryCache.memoryOnly()
        pops.resetForAccount(accountID: "B", historyCache: fresh)
        XCTAssertTrue(pops.stores.isEmpty)
        XCTAssertTrue(pops.poppedIDs.isEmpty)
        XCTAssertEqual(pops.draft(for: "a"), "")
        XCTAssertTrue(pops.historyCache === fresh)
        XCTAssertEqual(pops.owningAccountID, "B")
    }

    func testVisibleStoresExcludesClosed() {
        let pops = PopOutStore()
        XCTAssertTrue(pops.pop(chatID: "a"))
        XCTAssertTrue(pops.pop(chatID: "b"))
        pops.close(chatID: "a")
        // pollOpenChat must only poll these: a closed (cached) window is
        // never polled, so it can neither read nor persist cross-account.
        let visible = pops.visibleStores()
        XCTAssertEqual(visible.count, 1)
        XCTAssertTrue(visible[0] === pops.store(for: "b"))
    }

    func testMeetingPopOutResetForAccountDropsRegistry() {
        let pops = MeetingPopOutStore()
        XCTAssertTrue(pops.pop(key: "m1", subject: "Standup"))
        pops.saveDraft("notes", for: "m1")
        XCTAssertNotNil(pops.chatStores["m1"])
        pops.resetForAccount(accountID: "B")
        XCTAssertTrue(pops.chatStores.isEmpty)
        XCTAssertTrue(pops.rosterStores.isEmpty)
        XCTAssertTrue(pops.poppedKeys.isEmpty)
        XCTAssertEqual(pops.owningAccountID, "B")
    }

    func testFilePopOutResetForAccountDropsEntries() {
        let pops = FilePopOutStore()
        let file = SharedFile(id: "f1", name: "a.txt", size: 1)
        XCTAssertNotNil(pops.pop(chatID: "c1", file: file))
        pops.resetForAccount(accountID: "B")
        XCTAssertTrue(pops.entries.isEmpty)
        XCTAssertTrue(pops.poppedKeys.isEmpty)
        XCTAssertEqual(pops.owningAccountID, "B")
    }

    // MARK: - A6: stale list loads never populate the new account

    func testRecordingsStaleLoadDrops() async throws {
        let gate = Gate()
        let aRows = RecordingsTests.items()
        XCTAssertFalse(aRows.isEmpty)
        let vm = RecordingsViewModel(
            listFetcher: {
                gate.enter()
                return RecordingsResponse(ok: true, recordings: aRows)
            },
            playerFactory: { _ in AVPlayer() },
            openURL: { _ in true })
        vm.snapshots = SectionCache.memoryOnly()
        vm.resetForAccount(accountID: "A")
        let flight = Task { await vm.load() }
        await fulfillment(of: [gate.started], timeout: 5)
        // Switch + cache swap mid-flight (attachSectionCache), then let
        // A's response land: nothing may publish or persist.
        vm.resetForAccount(accountID: "B")
        vm.snapshots = SectionCache.memoryOnly()
        gate.release.signal()
        await flight.value
        XCTAssertTrue(vm.items.isEmpty)
        XCTAssertEqual(vm.owningAccountID, "B")
        let saved = vm.snapshots?.load(
            [RecordingItem].self, key: RecordingsViewModel.snapshotKey)
        XCTAssertNil(saved)
    }

    func testTranscriptsStaleLoadDrops() async throws {
        let gate = Gate()
        let aRows = TranscriptsTests.items()
        XCTAssertFalse(aRows.isEmpty)
        let vm = TranscriptsViewModel(
            listFetcher: {
                gate.enter()
                return TranscriptsResponse(ok: true, transcripts: aRows)
            },
            downloadFetcher: { _, _, dest in dest },
            recordingLookup: { _ in nil },
            openURL: { _ in true })
        vm.snapshots = SectionCache.memoryOnly()
        vm.resetForAccount(accountID: "A")
        let flight = Task { await vm.load() }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        vm.snapshots = SectionCache.memoryOnly()
        gate.release.signal()
        await flight.value
        XCTAssertTrue(vm.items.isEmpty)
        XCTAssertEqual(vm.owningAccountID, "B")
        let saved = vm.snapshots?.load(
            [TranscriptItem].self, key: TranscriptsViewModel.snapshotKey)
        XCTAssertNil(saved)
    }

    func testTeamsResetInvalidatesStaleLoad() async throws {
        let gate = Gate()
        let vm = TeamsViewModel(fetcher: {
            gate.enter()
            return TeamsResponse(ok: true, teams: [
                TeamItem(teamId: "t1", name: "T", channels: []),
            ])
        })
        vm.resetForAccount(accountID: "A")
        let flight = Task { await vm.load() }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        gate.release.signal()
        await flight.value
        XCTAssertTrue(vm.teams.isEmpty)
        XCTAssertEqual(vm.owningAccountID, "B")
    }

    func testTeamsResetClearsModerationAndVisibility() async {
        let vm = TeamsViewModel(
            moderationFetcher: { _, _ in ChannelModeration(
                userNewMessageRestriction: "everyone", replyRestriction: nil,
                allowBots: nil, allowConnectors: nil) })
        await vm.refreshModeration(teamID: "t", channelID: "c")
        XCTAssertFalse(vm.moderation.isEmpty)
        vm.resetForAccount(accountID: "B")
        XCTAssertTrue(vm.moderation.isEmpty)
        XCTAssertTrue(vm.visibility.isEmpty)
        XCTAssertEqual(vm.owningAccountID, "B")
    }

    func testShiftsSupersededFetchSkipsSnapshotSave() async throws {
        let gate = Gate()
        let store = ShiftsStore(week: { _ in
            gate.enter()
            return ShiftsTests.weekJSON()
        })
        store.snapshots = SectionCache.memoryOnly()
        store.resetForAccount(accountID: "A")
        store.setTeams([ShiftTeam(id: "team-1", name: "Store")])
        store.open(teamID: "team-1")
        await fulfillment(of: [gate.started], timeout: 5)
        // Switch mid-fetch, swap the cache, then let A's week land.
        store.resetForAccount(accountID: "B")
        store.snapshots = SectionCache.memoryOnly()
        gate.release.signal()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNil(store.week)
        XCTAssertEqual(store.owningAccountID, "B")
        let saved = store.snapshots?.load(
            ShiftsStore.Snapshot.self, key: ShiftsStore.snapshotKey)
        XCTAssertNil(saved)
    }

    func testPlannerStaleLoadDrops() async throws {
        let gate = Gate()
        let vm = PlannerViewModel(
            teamsFetcher: {
                gate.enter()
                return TeamsResponse(ok: true, teams: [
                    TeamItem(teamId: "t1", name: "T", channels: []),
                ])
            },
            plansFetcher: { _ in PlannerPlansResponse(
                ok: true, group_id: "t1", plans: []) })
        vm.snapshots = SectionCache.memoryOnly()
        vm.resetForAccount(accountID: "A")
        let flight = Task { await vm.load() }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        vm.snapshots = SectionCache.memoryOnly()
        gate.release.signal()
        await flight.value
        XCTAssertTrue(vm.teams.isEmpty)
        XCTAssertEqual(vm.owningAccountID, "B")
    }
}
