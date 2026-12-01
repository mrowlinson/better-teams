// Misc5FixesTests.swift — F2 row221 synthetic pins: General refusal at
// command level, private/shared moderation gating, concurrent
// join/create single-flight, Shifts reset clearing rights, fresh
// description winning a partial read, unknown owner denying. Fakes
// only: nothing reaches the service.
import XCTest

@testable import OstMacCore

@MainActor
final class Misc5FixesTests: XCTestCase {
    nonisolated static let generalMessage =
        "The General channel's moderation can't be changed (Teams allows it only on standard channels)."

    private nonisolated static func generalTeam() -> [TeamItem] {
        [TeamItem(teamId: "t", name: "Team", channels: [
            TeamChannel(channelId: "g", name: "General"),
            TeamChannel(channelId: "c", name: "Ops"),
        ])]
    }

    private func loadedGeneral(deleter: @escaping TeamsViewModel.ChannelDeleter = { _, _ in },
                               archiver: @escaping TeamsViewModel.ChannelArchiver = { _, _ in }) async -> TeamsViewModel {
        let vm = TeamsViewModel(
            fetcher: { TeamsResponse(ok: true, teams: Self.generalTeam()) },
            channelArchiver: archiver,
            channelDeleter: deleter)
        await vm.load()
        return vm
    }

    func testDeleteGeneralRefusedAtCommandLevel() async {
        let calls = LockedBox(0)
        let vm = await loadedGeneral(deleter: { _, _ in calls.value += 1 })
        let ok = await vm.deleteChannel(teamID: "t", channelID: "g")
        XCTAssertFalse(ok)
        XCTAssertEqual(vm.actionError, Self.generalMessage)
        XCTAssertEqual(calls.value, 0)
        XCTAssertTrue(vm.teams[0].channels.contains { $0.channelId == "g" })
    }

    func testArchiveGeneralRefusedAtCommandLevel() async {
        let calls = LockedBox(0)
        let vm = await loadedGeneral(archiver: { _, _ in calls.value += 1 })
        let ok = await vm.archiveChannel(teamID: "t", channelID: "g")
        XCTAssertFalse(ok)
        XCTAssertEqual(vm.actionError, Self.generalMessage)
        XCTAssertEqual(calls.value, 0)
        XCTAssertNil(vm.teams[0].channels.first { $0.channelId == "g" }?.isArchived)
    }

    func testPrivateSharedModerationGated() async {
        let calls = LockedBox(0)
        let rows = [TeamItem(teamId: "t", name: "Team", channels: [
            TeamChannel(channelId: "p", name: "Priv", membershipType: "private"),
            TeamChannel(channelId: "s", name: "Shared", membershipType: "shared"),
            TeamChannel(channelId: "c", name: "Ops"),
        ])]
        let vm = TeamsViewModel(
            fetcher: { TeamsResponse(ok: true, teams: rows) },
            ownerCheck: { _ in true },
            settingsFetcher: { _ in TeamMemberSettings() },
            moderationUpdater: { _, _, _, _ in calls.value += 1 })
        await vm.load()
        await vm.refreshOwnership()
        let priv = await vm.updateModeration(teamID: "t", channelID: "p", posts: .moderators, replies: nil)
        XCTAssertFalse(priv)
        XCTAssertEqual(vm.actionError,
                       "Moderation can't be changed on private or shared channels (Teams allows it only on standard channels).")
        let shared = await vm.updateModeration(teamID: "t", channelID: "s", posts: .moderators, replies: nil)
        XCTAssertFalse(shared)
        XCTAssertEqual(calls.value, 0)
        // Menu path agrees: owners keep the control, members are refused.
        XCTAssertEqual(vm.permission(.edit, teamID: "t", channelID: "p"), .allowed)
        let memberVM = TeamsViewModel(
            fetcher: { TeamsResponse(ok: true, teams: rows) },
            ownerCheck: { _ in false },
            settingsFetcher: { _ in TeamMemberSettings() },
            moderationUpdater: { _, _, _, _ in calls.value += 1 })
        await memberVM.load()
        await memberVM.refreshOwnership()
        XCTAssertEqual(memberVM.permission(.edit, teamID: "t", channelID: "p"),
                       .denied("Only team owners can edit private or shared channels."))
        XCTAssertEqual(calls.value, 0)
    }

    func testConcurrentJoinSingleFlight() async {
        let calls = LockedBox(0)
        let entered = LockedBox(false)
        let release = LockedBox(false)
        let vm = TeamsViewModel(
            fetcher: { TeamsResponse(ok: true, teams: []) },
            joiner: { _ in
                entered.value = true
                while !release.value { Thread.sleep(forTimeInterval: 0.001) }
                calls.value += 1
                return TeamJoinResponse(ok: true, team_id: "j")
            })
        async let first: Void = vm.join(teamID: "j")
        var joinInFlight = false
        for _ in 0..<2000 {
            if entered.value { joinInFlight = true; break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(joinInFlight, "first join never went in flight")
        await vm.join(teamID: "j") // second: no-op while in flight
        release.value = true
        await first
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(vm.joinsCompleted, 1)
        XCTAssertTrue(vm.joiningIDs.isEmpty)
    }

    func testConcurrentCreateSingleFlight() async {
        let calls = LockedBox(0)
        let entered = LockedBox(false)
        let release = LockedBox(false)
        let vm = TeamsViewModel(
            fetcher: { TeamsResponse(ok: true, teams: []) },
            teamCreator: { name, _ in
                entered.value = true
                while !release.value { Thread.sleep(forTimeInterval: 0.001) }
                calls.value += 1
                return TeamCreateResponse(ok: true, team: TeamItem(teamId: "n", name: name, channels: []))
            })
        async let first: Void = vm.createTeam(name: "N", description: nil)
        var createInFlight = false
        for _ in 0..<2000 {
            if entered.value { createInFlight = true; break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(createInFlight, "first create never went in flight")
        await vm.createTeam(name: "N", description: nil) // second: no-op while in flight
        release.value = true
        await first
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(vm.teamsCreated, 1)
        XCTAssertFalse(vm.teamCreating)
    }

    func testShiftsResetClearsRights() async throws {
        let s = ShiftsStore(week: { _ in ShiftsDemo.response(teamID: "team-1") },
                            members: { _ in ShiftsWriteGuardTests.roster() },
                            writer: ShiftsWriteGuardTests.failingWriter())
        s.adoptOwn("u-owner")
        s.setTeams([ShiftTeam(id: "team-1", name: "Store")])
        s.open(teamID: "team-1")
        var managersLanded = false
        for _ in 0..<200 {
            if !s.managerUserIDs.isEmpty { managersLanded = true; break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(managersLanded, "managers never landed")
        s.setRequests([ShiftChangeRequest(id: "q1", kind: "swap", state: "pending")], error: "e")
        s.note("Published.")
        XCTAssertTrue(s.isManager)
        s.resetForAccount(accountID: "b")
        XCTAssertFalse(s.isManager)
        XCTAssertTrue(s.managerUserIDs.isEmpty)
        XCTAssertTrue(s.requests.isEmpty)
        XCTAssertNil(s.requestsError)
        XCTAssertNil(s.notice)
    }

    func testFreshDescriptionWinsPartialRead() {
        let vm = TeamsViewModel(fetcher: {
            TeamsResponse(ok: true, teams: [TeamItem(
                teamId: "t", name: "N", channels: [TeamChannel(channelId: "g", name: "General")],
                description: "old", isArchived: true)])
        })
        // Seed synchronously through the public apply path.
        vm.apply([TeamItem(teamId: "t", name: "N",
                           channels: [TeamChannel(channelId: "g", name: "General")],
                           description: "old", isArchived: true)])
        // Empty-channel read: channels kept, fresh description wins,
        // isArchived stays prev-wins by design (the list never reports it).
        vm.apply([TeamItem(teamId: "t", name: "N2", channels: [],
                           description: "new", isArchived: false)])
        XCTAssertEqual(vm.teams[0].channels.count, 1)
        XCTAssertEqual(vm.teams[0].description, "new")
        XCTAssertEqual(vm.teams[0].isArchived, true)
    }

    func testUnknownOwnerDenied() {
        let open = TeamMemberSettings(allowDeleteChannels: true, allowCreateUpdateChannels: true)
        XCTAssertEqual(ChannelRights.evaluate(.delete, isGeneral: false, isOwner: nil, settings: open),
                       .denied("Couldn't confirm team ownership, so this channel can't be deleted."))
        XCTAssertEqual(ChannelRights.evaluate(.edit, isGeneral: false, isOwner: nil, settings: open),
                       .denied("Couldn't confirm team ownership, so this channel can't be edited."))
    }
}
