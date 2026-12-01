// TeamsRestoreReviewTests.swift — review-cal1 C4 regression tests:
// failing team/channel writes restore only their own row; a sync
// whose fetch straddles a finished write refetches instead of
// clobbering it; a refused folder move restores only its own chat.
// Synthetic data, stub seams.
//
// Concurrency shape (deterministic): the A-side seam signals when A's
// optimistic prefix has run, the test then lands B's edit to
// completion, and only then lets A's write fail. Unfixed code restores
// whole collections (or applies a stale fetch) here, erasing B.
import XCTest
@testable import OstMacCore

@MainActor
final class TeamsRestoreReviewTests: XCTestCase {
    nonisolated static func rows() -> [TeamItem] {
        [TeamItem(teamId: "team-1", name: "Engineering",
                  channels: [TeamChannel(channelId: "19:a@thread.tacv2", name: "General"),
                             TeamChannel(channelId: "19:b@thread.tacv2", name: "Builds")]),
         TeamItem(teamId: "team-2", name: "Design",
                  channels: [TeamChannel(channelId: "19:d@thread.tacv2", name: "General")])]
    }

    func testUpdateTeamFailurePreservesConcurrentEditOnSameTeam() async {
        let aStarted = LockedBox(false)
        let vm = TeamsViewModel(
            fetcher: { TeamsResponse(ok: true, teams: Self.rows()) },
            ownerCheck: { _ in true },
            teamUpdater: { _, name, _ in
                if name == "Slow" {
                    aStarted.value = true
                    Thread.sleep(forTimeInterval: 0.3)
                    throw CoreCallError.failed("boom")
                }
            })
        await vm.load()
        await vm.refreshOwnership()
        let taskA = Task { await vm.updateTeam(teamID: "team-1", name: "Slow", description: nil) }
        let sawPrefix = await TestWait.until { aStarted.value }
        XCTAssertTrue(sawPrefix)
        // The newer edit wins over the failed one, even out of order.
        let ok = await vm.updateTeam(teamID: "team-1", name: "Fast", description: nil)
        XCTAssertTrue(ok)
        let failedResult = await taskA.value
        XCTAssertFalse(failedResult)
        XCTAssertEqual(vm.teams.first { $0.teamId == "team-1" }?.name, "Fast")
        XCTAssertNotNil(vm.actionError)
    }

    func testUpdateTeamFailurePreservesOtherTeamEdit() async {
        let aStarted = LockedBox(false)
        let vm = TeamsViewModel(
            fetcher: { TeamsResponse(ok: true, teams: Self.rows()) },
            ownerCheck: { _ in true },
            teamUpdater: { _, name, _ in
                if name == "Slow" {
                    aStarted.value = true
                    Thread.sleep(forTimeInterval: 0.3)
                    throw CoreCallError.failed("boom")
                }
            })
        await vm.load()
        await vm.refreshOwnership()
        let taskA = Task { await vm.updateTeam(teamID: "team-1", name: "Slow", description: nil) }
        let sawPrefix = await TestWait.until { aStarted.value }
        XCTAssertTrue(sawPrefix)
        let ok = await vm.updateTeam(teamID: "team-2", name: "New2", description: nil)
        XCTAssertTrue(ok)
        let failedResult = await taskA.value
        XCTAssertFalse(failedResult, "A's own failure still reports")
        XCTAssertEqual(vm.teams.first { $0.teamId == "team-1" }?.name, "Engineering", "A rolled back")
        XCTAssertEqual(vm.teams.first { $0.teamId == "team-2" }?.name, "New2", "B's edit survives")
    }

    func testDeleteChannelFailurePreservesOtherTeamEdit() async {
        let aStarted = LockedBox(false)
        let vm = TeamsViewModel(
            fetcher: { TeamsResponse(ok: true, teams: Self.rows()) },
            channelDeleter: { _, channelID in
                if channelID == "19:b@thread.tacv2" {
                    aStarted.value = true
                    Thread.sleep(forTimeInterval: 0.3)
                    throw CoreCallError.failed("boom")
                }
            })
        await vm.load()
        let taskA = Task { await vm.deleteChannel(teamID: "team-1", channelID: "19:b@thread.tacv2") }
        let sawPrefix = await TestWait.until { aStarted.value }
        XCTAssertTrue(sawPrefix)
        let okB = await vm.deleteChannel(teamID: "team-2", channelID: "19:d@thread.tacv2")
        XCTAssertTrue(okB)
        let failedResult = await taskA.value
        XCTAssertFalse(failedResult)
        XCTAssertTrue(
            vm.teams.first { $0.teamId == "team-1" }?.channels.contains {
                $0.channelId == "19:b@thread.tacv2"
            } ?? false, "A's channel comes back")
        XCTAssertFalse(
            vm.teams.first { $0.teamId == "team-2" }?.channels.contains {
                $0.channelId == "19:d@thread.tacv2"
            } ?? true, "B's delete survives")
    }

    func testSyncRefetchesWhenWriteFinishesMidFetch() async {
        let server = LockedBox(Self.rows())
        let calls = LockedBox(0)
        let started = LockedBox(false)
        let vm = TeamsViewModel(
            fetcher: {
                let n = calls.mutate { $0 += 1; return $0 }
                if n == 2 {
                    // First sync fetch: capture the pre-write snapshot,
                    // then stall so the write below lands mid-fetch.
                    let snap = server.value
                    started.value = true
                    Thread.sleep(forTimeInterval: 0.3)
                    return TeamsResponse(ok: true, teams: snap)
                }
                return TeamsResponse(ok: true, teams: server.value)
            },
            ownerCheck: { _ in true },
            teamUpdater: { _, name, _ in
                // Read-your-writes: the rename reaches the server.
                if let name {
                    server.mutate {
                        $0[0] = TeamItem(
                            teamId: "team-1", name: name,
                            channels: $0[0].channels)
                    }
                }
            })
        await vm.load()
        await vm.refreshOwnership()
        let task = Task { await vm.sync() }
        let sawStart = await TestWait.until { started.value }
        XCTAssertTrue(sawStart)
        let ok = await vm.updateTeam(teamID: "team-1", name: "Renamed", description: nil)
        XCTAssertTrue(ok)
        let syncedResult = await task.value
        XCTAssertTrue(syncedResult)
        // load + stale fetch + refetch: the stale snapshot is never
        // applied over the newer optimistic rename.
        XCTAssertEqual(calls.value, 3)
        XCTAssertEqual(vm.teams.first { $0.teamId == "team-1" }?.name, "Renamed")
    }

    func testMoveFailurePreservesConcurrentMove() async {
        let store = FolderStore(defaults: UserDefaults(suiteName: "cal1-\(UUID().uuidString)")!)
        store.applyServer([ServerChatFolder(id: "fav", name: "Favorites", folder_type: "Favorites",
                                            item_ids: ["19:a@thread.v2"])])
        let aStarted = LockedBox(false)
        store.serverMover = { chat, _ in
            if chat == "48:notes" {
                aStarted.value = true
                Thread.sleep(forTimeInterval: 0.3)
                throw CoreCallError.failed("folder_move: 403")
            }
            return ChatFoldersResponse(ok: true, folders: [ServerChatFolder(
                id: "fav", name: "Favorites", folder_type: "Favorites", item_ids: [])])
        }
        let taskA = Task { await store.moveOnServer(chatID: "48:notes", to: "fav") }
        let sawPrefix = await TestWait.until { aStarted.value }
        XCTAssertTrue(sawPrefix)
        // B's move (19:a out of Favorites) commits while A's is in flight.
        await store.moveOnServer(chatID: "19:a@thread.v2", to: nil)
        await taskA.value
        XCTAssertNotNil(store.serverSyncError, "A's refusal still reports")
        XCTAssertNil(store.serverAssignments["19:a@thread.v2"], "B's move survives A's refusal")
        XCTAssertTrue(store.favoriteIDs.isEmpty)
    }
}
