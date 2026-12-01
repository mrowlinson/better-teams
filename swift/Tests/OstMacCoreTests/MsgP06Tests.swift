// MsgP06Tests.swift — lane msg-p06 (Part 2 §1 blockers).
// P2-B11 (AVCC strict parser) tests live in AvTests.swift.
// P2-B12: stale administrative state must never install across an
// account change. Every test uses gated mock fetchers + memory-only
// caches (no network, no keychain): each fails on the unfixed code
// (whole-tree restore, unguarded publish, leftover selection state)
// and passes post-fix.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP06Tests: XCTestCase {
    struct Boom: Error {}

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

    nonisolated static func rows() -> [TeamItem] {
        [TeamItem(teamId: "team-1", name: "Engineering",
                  channels: [TeamChannel(channelId: "c1", name: "Todo")]),
         TeamItem(teamId: "team-2", name: "Lonely", channels: [])]
    }

    func teamsModel(
        owner: @escaping @Sendable (String) throws -> Bool = { _ in true },
        settings: @escaping @Sendable (String) throws -> TeamMemberSettings = { _ in TeamMemberSettings() },
        updater: @escaping @Sendable (String, String, String?, String?) throws -> Void = { _, _, _, _ in },
        archiver: @escaping @Sendable (String, String) throws -> Void = { _, _ in },
        unarchiver: @escaping @Sendable (String, String) throws -> Void = { _, _ in },
        teamArchiver: @escaping @Sendable (String) throws -> Void = { _ in },
        teamUnarchiver: @escaping @Sendable (String) throws -> Void = { _ in },
        teamDeleter: @escaping @Sendable (String) throws -> Void = { _ in },
        teamLeaver: @escaping @Sendable (String) throws -> Void = { _ in },
        teamUpdater: @escaping @Sendable (String, String?, String?) throws -> Void = { _, _, _ in },
        rows: [TeamItem]? = nil
    ) -> TeamsViewModel {
        TeamsViewModel(
            fetcher: { TeamsResponse(ok: true, teams: rows ?? Self.rows()) },
            channelArchiver: archiver,
            channelUnarchiver: unarchiver,
            channelUpdater: updater,
            teamLeaver: teamLeaver,
            ownerCheck: owner,
            settingsFetcher: settings,
            teamUpdater: teamUpdater,
            teamArchiver: teamArchiver,
            teamUnarchiver: teamUnarchiver,
            teamDeleter: teamDeleter)
    }

    // MARK: - runOwnership: stale answers never mark the new account

    func testStaleOwnershipNeverMarksNewAccount() async throws {
        let gate = Gate()
        let vm = teamsModel(owner: { _ in gate.enter(); return true })
        vm.resetForAccount(accountID: "A")
        await vm.load()
        let flight = Task { await vm.refreshOwnership() }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        gate.release.signal()
        await flight.value
        XCTAssertTrue(vm.ownedTeamIDs.isEmpty)
        XCTAssertTrue(vm.notOwnedTeamIDs.isEmpty)
        XCTAssertTrue(vm.memberSettings.isEmpty)
        XCTAssertEqual(vm.owningAccountID, "B")
    }

    // MARK: - update/delete/archive/leave: stale failures restore nothing

    func testStaleUpdateChannelFailureRestoresNothing() async throws {
        let gate = Gate()
        let vm = teamsModel(updater: { _, _, _, _ in gate.enter(); throw Boom() })
        vm.resetForAccount(accountID: "A")
        await vm.load()
        let flight = Task {
            await vm.updateChannel(teamID: "team-1", channelID: "c1", name: "New", description: nil)
        }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        gate.release.signal()
        let ok = await flight.value
        XCTAssertFalse(ok)
        // B's tree stays empty: A's whole tree must not come back.
        XCTAssertTrue(vm.teams.isEmpty)
        XCTAssertNil(vm.actionError)
        XCTAssertEqual(vm.owningAccountID, "B")
    }

    func testStaleUpdateChannelSuccessTouchesNothing() async throws {
        let gate = Gate()
        let vm = teamsModel(updater: { _, _, _, _ in gate.enter() })
        vm.snapshots = SectionCache.memoryOnly()
        vm.resetForAccount(accountID: "A")
        await vm.load()
        let flight = Task {
            await vm.updateChannel(teamID: "team-1", channelID: "c1", name: "New", description: nil)
        }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        vm.snapshots = SectionCache.memoryOnly()
        gate.release.signal()
        let ok = await flight.value
        XCTAssertFalse(ok)
        XCTAssertTrue(vm.teams.isEmpty)
        XCTAssertNil(vm.snapshots?.load(
            [TeamItem].self, key: TeamsViewModel.snapshotKey))
    }

    func testFailedUpdateChannelRestoresOnlyThatChannel() async throws {
        let gate = Gate()
        let vm = teamsModel(
            updater: { _, _, _, _ in gate.enter(); throw Boom() },
            teamUpdater: { _, _, _ in })
        vm.resetForAccount(accountID: "A")
        await vm.load()
        await vm.refreshOwnership()
        let flight = Task {
            await vm.updateChannel(teamID: "team-1", channelID: "c1", name: "New", description: nil)
        }
        await fulfillment(of: [gate.started], timeout: 5)
        // A concurrent rename of the OTHER team lands while the channel
        // write is in flight: the failure must not roll it back.
        let renamed = await vm.updateTeam(teamID: "team-2", name: "Renamed", description: nil)
        XCTAssertTrue(renamed)
        gate.release.signal()
        let ok = await flight.value
        XCTAssertFalse(ok)
        XCTAssertEqual(
            vm.teams.first { $0.teamId == "team-1" }?.channels.first?.name, "Todo")
        XCTAssertEqual(
            vm.teams.first { $0.teamId == "team-2" }?.name, "Renamed")
        XCTAssertNotNil(vm.actionError)
    }

    func testStaleChannelArchiveFailureRestoresNothing() async throws {
        let gate = Gate()
        let vm = teamsModel(archiver: { _, _ in gate.enter(); throw Boom() })
        vm.resetForAccount(accountID: "A")
        await vm.load()
        let flight = Task { await vm.archiveChannel(teamID: "team-1", channelID: "c1") }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        gate.release.signal()
        let ok = await flight.value
        XCTAssertFalse(ok)
        XCTAssertTrue(vm.teams.isEmpty)
        XCTAssertNil(vm.actionError)
    }

    func testStaleTeamArchiveFailureRestoresNothing() async throws {
        let gate = Gate()
        let vm = teamsModel(
            owner: { _ in true }, teamArchiver: { _ in gate.enter(); throw Boom() })
        vm.resetForAccount(accountID: "A")
        await vm.load()
        await vm.refreshOwnership()
        let flight = Task { await vm.archiveTeam(teamID: "team-1") }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        gate.release.signal()
        let ok = await flight.value
        XCTAssertFalse(ok)
        XCTAssertTrue(vm.teams.isEmpty)
        XCTAssertNil(vm.actionError)
    }

    func testStaleTeamDeleteFailureResurrectsNothing() async throws {
        let gate = Gate()
        let vm = teamsModel(
            owner: { _ in true }, teamDeleter: { _ in gate.enter(); throw Boom() })
        vm.resetForAccount(accountID: "A")
        await vm.load()
        await vm.refreshOwnership()
        let flight = Task { await vm.deleteTeam(teamID: "team-1") }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        gate.release.signal()
        let ok = await flight.value
        XCTAssertFalse(ok)
        XCTAssertTrue(vm.teams.isEmpty)
        XCTAssertNil(vm.actionError)
    }

    func testStaleLeaveFailureResurrectsNothing() async throws {
        let gate = Gate()
        let vm = teamsModel(teamLeaver: { _ in gate.enter(); throw Boom() })
        vm.resetForAccount(accountID: "A")
        await vm.load()
        let flight = Task { await vm.leaveTeam(teamID: "team-1") }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        gate.release.signal()
        let ok = await flight.value
        XCTAssertFalse(ok)
        XCTAssertTrue(vm.teams.isEmpty)
        XCTAssertNil(vm.actionError)
    }

    // MARK: - Planner: stale detail/comment work publishes nothing

    func plannerModel(
        details: @escaping @Sendable (String) throws -> PlannerDetailsResponse,
        comments: @escaping @Sendable (String, String) throws -> PlannerCommentsResponse = { _, _ in
            PlannerCommentsResponse(ok: true, group_id: nil, thread_id: nil, posts: [])
        },
        poster: @escaping @Sendable (String, String, String) throws -> Void = { _, _, _ in }
    ) -> PlannerViewModel {
        PlannerViewModel(
            teamsFetcher: { PlannerTests.teamsJSON() },
            plansFetcher: { _ in PlannerTests.plansJSON() },
            bucketsFetcher: { _ in PlannerTests.bucketsJSON() },
            tasksFetcher: { _ in
                PlannerTasksResponse(ok: true, plan_id: "P1", tasks: [
                    PlannerTask(taskId: "T9", planId: "P1", bucketId: "B1",
                                title: "Threaded", threadID: "th9"),
                ])
            },
            detailsFetcher: details,
            commentFetcher: poster,
            commentsFetcher: comments)
    }

    func testPlannerStaleDetailsNeverPublish() async throws {
        let gate = Gate()
        let vm = plannerModel(details: { _ in
            gate.enter()
            throw Boom()
        })
        vm.resetForAccount(accountID: "A")
        vm.loadDetails(taskID: "T9")
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        gate.release.signal()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(vm.detailsByTask.isEmpty)
        XCTAssertNil(vm.boardError)
    }

    func testPlannerCurrentDetailsStillPublish() async throws {
        let vm = plannerModel(details: { id in
            PlannerDetailsResponse(ok: true, task_id: id, details: .init())
        })
        vm.resetForAccount(accountID: "A")
        vm.loadDetails(taskID: "T9")
        let ok = try await TestWait.untilThrowing { vm.detailsByTask["T9"] != nil }
        XCTAssertTrue(ok)
    }

    func testPlannerStaleCommentsNeverPublish() async throws {
        let gate = Gate()
        let vm = plannerModel(
            details: { id in PlannerDetailsResponse(ok: true, task_id: id, details: .init()) },
            comments: { _, _ in
                gate.enter()
                throw Boom()
            })
        vm.resetForAccount(accountID: "A")
        await vm.load()
        XCTAssertFalse(vm.tasks.isEmpty)
        vm.loadComments(taskID: "T9")
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        gate.release.signal()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(vm.commentsByThread.isEmpty)
        XCTAssertNil(vm.boardError)
    }

    func testPlannerStalePostNeverPublishes() async throws {
        let gate = Gate()
        let vm = plannerModel(
            details: { id in PlannerDetailsResponse(ok: true, task_id: id, details: .init()) },
            comments: { _, _ in
                PlannerCommentsResponse(ok: true, group_id: "G1", thread_id: "th9", posts: [])
            },
            poster: { _, _, _ in gate.enter(); throw Boom() })
        vm.resetForAccount(accountID: "A")
        await vm.load()
        XCTAssertFalse(vm.tasks.isEmpty)
        let post = Task { await vm.postComment(taskID: "T9", text: "hello") }
        await fulfillment(of: [gate.started], timeout: 5)
        vm.resetForAccount(accountID: "B")
        gate.release.signal()
        await post.value
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue((vm.commentsByThread["th9"] ?? []).isEmpty)
        XCTAssertNil(vm.boardError)
    }

    // MARK: - Transcripts: reset ends the selection lifecycle

    func testTranscriptsResetClearsSensitiveChildren() async throws {
        let vtt = "WEBVTT\n\n00:00.000 --> 00:05.000\nhello\n"
        let vm = TranscriptsTests.model(
            list: { TranscriptsResponse(ok: true, transcripts: TranscriptsTests.items()) },
            download: TranscriptsTests.vttDownload(vtt))
        vm.resetForAccount(accountID: "A")
        await vm.load()
        XCTAssertFalse(vm.items.isEmpty)
        vm.select(vm.items[0])
        let loaded = try await TestWait.untilThrowing(ceiling: 10) { !vm.cues.isEmpty }
        XCTAssertTrue(loaded)
        XCTAssertNotNil(vm.contentTitle)
        vm.resetForAccount(accountID: "B")
        XCTAssertTrue(vm.cues.isEmpty)
        XCTAssertNil(vm.contentTitle)
        XCTAssertNil(vm.selectedID)
        XCTAssertEqual(vm.content, .idle)
        XCTAssertEqual(vm.actionItems.state, .idle)
    }
}
