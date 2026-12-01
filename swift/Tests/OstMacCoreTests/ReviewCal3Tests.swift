// ReviewCal3Tests.swift — review-cal3 C10/C11/C12 regressions.
// C10: rights bound to (account, team), cleared on change, fail closed.
// C11: didWrite coalesces to one queue load; partial success preserved;
//   bare scope code maps to scope-pending; publish sends week bounds.
// C12: deletePlan clears + loads next once; identity threads through
//   adopt/add; no membership-id substitution. Stub fetchers only.
import XCTest

@testable import OstMacCore

/// Locked call counter for @Sendable writer stubs.
final class Cal3Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() {
        lock.lock()
        defer { lock.unlock() }
        n += 1
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return n
    }
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        n = 0
    }
}

/// Last share bounds seen by the stub writer.
final class Cal3ShareBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bounds: (String?, String?) = (nil, nil)
    func record(_ start: String?, _ end: String?) {
        lock.lock()
        defer { lock.unlock() }
        bounds = (start, end)
    }
    var start: String? {
        lock.lock()
        defer { lock.unlock() }
        return bounds.0
    }
    var end: String? {
        lock.lock()
        defer { lock.unlock() }
        return bounds.1
    }
}

@MainActor
final class ReviewCal3Tests: XCTestCase {
    // MARK: shared shifts fixtures

    nonisolated static func weekResp(team: String) -> ShiftWeekResponse {
        ShiftWeekResponse(
            ok: true, team_id: team, schedule: ShiftSchedule(enabled: true),
            shifts: [], timesOff: [], reasons: [])
    }

    nonisolated static func roster(owner: String = "u-owner") -> TeamMembersResponse {
        TeamMembersResponse(ok: true, teamId: "t", members: [
            TeamMember(id: "m-owner", displayName: "Owner", userId: owner,
                       roles: ["owner"], isOwner: true),
            TeamMember(id: "m-worker", displayName: "Worker", userId: "u-worker",
                       roles: [], isOwner: false),
        ])
    }

    /// Writer whose request reads count (per kind) and answer per team.
    nonisolated static func countingWriter(
        _ counter: Cal3Counter,
        rows: @escaping @Sendable (String, String) throws -> [ShiftChangeRequest] = { _, _ in [] },
        shareBox: Cal3ShareBox? = nil
    ) -> ShiftsWriter {
        ShiftsWriter(
            fetchRequests: { team, kind in
                counter.bump()
                return try rows(team, kind)
            },
            swapCreate: { _, _, _, _ in "q1" },
            offerCreate: { _, _, _, _ in "q2" },
            timeOffRequestCreate: { _, _, _, _, _ in "q3" },
            decide: { _, _, _, _, _ in },
            shiftCreate: { _, _, _, _, _, _, _ in "s1" },
            shiftUpdate: { _, _, _, _, _, _, _ in },
            shiftDelete: { _, _ in },
            timeOffCreate: { _, _, _, _, _ in "o1" },
            share: { _, _, start, end in shareBox?.record(start, end) })
    }

    func waitFor(_ what: String, _ cond: @escaping () -> Bool,
                 ceiling: Double = 5) async throws {
        let ok = await TestWait.until(ceiling: ceiling, cond)
        XCTAssertTrue(ok, "timed out waiting for \(what)")
    }

    // MARK: C10 — rights bound to (account, team)

    func testTeamSwitchClearsRightsFailClosed() async throws {
        let counter = Cal3Counter()
        let rA = ShiftChangeRequest(id: "rA", kind: "swap", state: "pending")
        let store = ShiftsStore(
            week: { Self.weekResp(team: $0) },
            members: { _ in Self.roster() },
            writer: Self.countingWriter(counter, rows: { team, kind in
                (team == "A" && kind == "swap") ? [rA] : []
            }))
        store.accountID = "acct"
        store.setTeams([ShiftTeam(id: "A", name: "A"), ShiftTeam(id: "B", name: "B")])
        store.adoptOwn("u-owner")
        store.open(teamID: "A")
        try await waitFor("A bound") { store.isManager }
        XCTAssertEqual(store.requests.map(\.id), ["rA"], "A's queue loaded")
        store.open(teamID: "B")
        // Synchronous fail-closed: no A rights/queue under B.
        XCTAssertTrue(store.managerUserIDs.isEmpty, "A owners must not leak into B")
        XCTAssertFalse(store.isManager, "gate closed until B's roster lands")
        XCTAssertTrue(store.requests.isEmpty, "A queue must not show under B")
        try await waitFor("B bound") { store.isManager }
        XCTAssertEqual(store.rightsTeamID, "B")
        XCTAssertTrue(store.requests.isEmpty, "B has no queue rows")
    }

    func testWeekNavigationKeepsOwnershipAnswer() async throws {
        let counter = Cal3Counter()
        let store = ShiftsStore(
            week: { Self.weekResp(team: $0) },
            members: { _ in
                Thread.sleep(forTimeInterval: 0.5)
                return Self.roster()
            },
            writer: Self.countingWriter(counter))
        store.accountID = "acct"
        store.setTeams([ShiftTeam(id: "A", name: "A")])
        store.adoptOwn("u-owner")
        store.open(teamID: "A")
        // Land the open first: the roster fetch (slow stub) is still in
        // flight behind the grid when the week turns.
        try await waitFor("grid lands") { store.week != nil }
        store.showWeek(offset: 1)
        try await waitFor("owners land despite week nav") { !store.managerUserIDs.isEmpty }
        XCTAssertTrue(store.isManager)
    }

    func testShowNoTeamsInvalidatesAndClears() async throws {
        let gate = DispatchSemaphore(value: 0)
        let counter = Cal3Counter()
        let store = ShiftsStore(
            week: { id in
                if id == "C" { gate.wait() }
                return Self.weekResp(team: id)
            },
            members: { _ in Self.roster() },
            writer: Self.countingWriter(counter))
        store.accountID = "acct"
        store.setTeams([ShiftTeam(id: "A", name: "A")])
        store.adoptOwn("u-owner")
        store.open(teamID: "A")
        try await waitFor("A bound") { store.isManager }
        store.open(teamID: "C") // in-flight behind the gate
        store.showNoTeams()
        XCTAssertTrue(store.managerUserIDs.isEmpty)
        XCTAssertTrue(store.requests.isEmpty)
        XCTAssertFalse(store.isManager)
        gate.signal()
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(store.state, .empty, "late C landing must not resurrect the grid")
        XCTAssertNil(store.week)
        XCTAssertNil(store.selectedTeamID)
        XCTAssertTrue(store.managerUserIDs.isEmpty)
    }

    // MARK: C11 — coalesced writes, partial success, scope, bounds

    func testDidWriteCoalescesToOneQueueLoad() async throws {
        let counter = Cal3Counter()
        let store = ShiftsStore(
            week: { Self.weekResp(team: $0) },
            members: { _ in Self.roster() },
            writer: Self.countingWriter(counter))
        store.setTeams([ShiftTeam(id: "A", name: "A")])
        store.adoptOwn("u-worker")
        store.open(teamID: "A")
        try await waitFor("open settles") { !store.isLoadingRequests && store.week != nil }
        let base = counter.count
        XCTAssertEqual(base, 3, "one queue load = 3 kind reads, got \(base)")
        _ = try await store.createSwapRequest(shiftID: "s1")
        try await waitFor("post-write settles") { !store.isLoadingRequests }
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(counter.count - base, 3,
                       "one write = one queue load (3 kind reads), got \(counter.count - base)")
    }

    func testPartialFailureKeepsLandedCategories() async throws {
        let counter = Cal3Counter()
        let r1 = ShiftChangeRequest(id: "r1", kind: "swap", state: "pending")
        let r2 = ShiftChangeRequest(id: "r2", kind: "timeoff", state: "approved")
        let store = ShiftsStore(
            week: { Self.weekResp(team: $0) },
            members: { _ in Self.roster() },
            writer: Self.countingWriter(counter, rows: { _, kind in
                switch kind {
                case "swap": return [r1]
                case "timeoff": return [r2]
                default: throw CoreCallError.failed("offer down")
                }
            }))
        store.setTeams([ShiftTeam(id: "A", name: "A")])
        store.open(teamID: "A")
        try await waitFor("partial lands") { store.requests.count == 2 }
        XCTAssertEqual(store.requests.map(\.id), ["r1", "r2"])
        XCTAssertEqual(store.requestsError, "Couldn't refresh some change requests.")
    }

    func testBareScopeCodeMapsToScopePending() {
        XCTAssertTrue(isShiftScopeError(CoreCallError.failed("scope")))
        XCTAssertTrue(isShiftScopeError(CoreCallError.failed("  scope  ")))
        XCTAssertTrue(isShiftScopeError(CoreCallError.failed(
            "schedule_requests: missing scope permissions for team")))
        XCTAssertTrue(isShiftScopeError(CoreCallError.failed("needs Schedule.ReadWrite.All")))
        XCTAssertFalse(isShiftScopeError(CoreCallError.failed("HTTP 404")))
        XCTAssertFalse(isShiftScopeError(CoreCallError.failed("telescope failure")))
    }

    func testPublishDraftsSendsWeekBounds() async throws {
        let counter = Cal3Counter()
        let box = Cal3ShareBox()
        let store = ShiftsStore(
            week: { Self.weekResp(team: $0) },
            members: { _ in Self.roster() },
            writer: Self.countingWriter(counter, shareBox: box))
        store.accountID = "acct"
        store.setTeams([ShiftTeam(id: "A", name: "A")])
        store.adoptOwn("u-owner")
        store.open(teamID: "A")
        try await waitFor("A bound") { store.isManager }
        let bounds = ShiftsStore.rangeBounds(weekStart: store.weekStart)
        try await store.publishDrafts(notifyTeam: false)
        XCTAssertEqual(box.start, bounds.0, "publish defaults to the shown week")
        XCTAssertEqual(box.end, bounds.1, "publish defaults to the shown week")
        try await store.publishDrafts(notifyTeam: false, wholeSchedule: true)
        XCTAssertNil(box.start, "explicit whole-schedule confirm sends nil bounds")
        XCTAssertNil(box.end, "explicit whole-schedule confirm sends nil bounds")
    }

    // MARK: C12 — planner identity

    nonisolated static func plannerPlans(ids: [(String, String)]) -> PlannerPlansResponse {
        let rows = ids.map { "{\"id\":\"\($0.0)\",\"title\":\"\($0.1)\"}" }.joined(separator: ",")
        return try! decodeOrThrow(
            PlannerPlansResponse.self,
            from: Data("{\"ok\":true,\"group_id\":\"g\",\"plans\":[\(rows)]}".utf8))
    }

    static func plannerModel(
        teams: [String] = ["G1", "G2"],
        plans: [String: [(String, String)]] = ["G1": [("P1", "One"), ("P2", "Two")]],
        boardCounts: Cal3Counter? = nil,
        members: TeamMembersResponse? = nil,
        slowAdd: Bool = false,
        slowPlan: Bool = false
    ) -> PlannerViewModel {
        let teamsResp = try! decodeOrThrow(
            TeamsResponse.self,
            from: Data("{\"ok\":true,\"teams\":[\(teams.map { "{\"id\":\"\($0)\",\"name\":\"\($0)\",\"channels\":[]}" }.joined(separator: ","))]}".utf8))
        return PlannerViewModel(
            teamsFetcher: { teamsResp },
            plansFetcher: { id in Self.plannerPlans(ids: plans[id] ?? []) },
            bucketsFetcher: { id in
                boardCounts?.bump()
                return try! decodeOrThrow(
                    PlannerBucketsResponse.self,
                    from: Data("{\"ok\":true,\"plan_id\":\"\(id)\",\"buckets\":[{\"id\":\"b-\(id)\",\"plan_id\":\"\(id)\",\"name\":\"Col\"}]}".utf8))
            },
            tasksFetcher: { id in
                try! decodeOrThrow(
                    PlannerTasksResponse.self,
                    from: Data("{\"ok\":true,\"plan_id\":\"\(id)\",\"tasks\":[{\"id\":\"t-\(id)\",\"plan_id\":\"\(id)\",\"bucket_id\":\"b-\(id)\",\"title\":\"in \(id)\",\"percent\":0,\"completed\":false,\"etag\":\"e\"}]}".utf8))
            },
            addFetcher: { planID, bucketID, title in
                if slowAdd { Thread.sleep(forTimeInterval: 0.4) }
                return try! decodeOrThrow(
                    PlannerTaskResult.self,
                    from: Data("{\"ok\":true,\"task\":{\"id\":\"T-new\",\"plan_id\":\"\(planID)\",\"bucket_id\":\"\(bucketID)\",\"title\":\"\(title)\",\"percent\":0,\"completed\":false,\"etag\":\"e\"}}".utf8))
            },
            membersFetcher: members.map { resp in { _ in resp } },
            createPlanFetcher: { team, title in
                if slowPlan { Thread.sleep(forTimeInterval: 0.3) }
                return try! decodeOrThrow(
                    PlannerPlanResult.self,
                    from: Data("{\"ok\":true,\"plan\":{\"id\":\"P9\",\"title\":\"\(title)\"}}".utf8))
            },
            deletePlanFetcher: { _ in },
            createBucketFetcher: nil)
    }

    func testDeletePlanClearsBoardAndLoadsNextOnce() async throws {
        let counts = Cal3Counter()
        let model = Self.plannerModel(boardCounts: counts)
        await model.load()
        counts.reset()
        XCTAssertEqual(model.selectedPlanID, "P1")
        XCTAssertEqual(model.tasks.first?.taskId, "t-P1")
        model.deletePlan(planID: "P1")
        try await waitFor("next board shows") {
            model.selectedPlanID == "P2" && model.tasks.first?.taskId == "t-P2"
        }
        XCTAssertEqual(model.buckets.first?.bucketId, "b-P2")
        XCTAssertFalse(model.plans.contains(where: { $0.planId == "P1" }))
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(counts.count, 1, "next board loads exactly once, got \(counts.count)")
    }

    func testCreatePlanFilesUnderCapturedTeam() async throws {
        let model = Self.plannerModel(slowPlan: true)
        await model.load()
        XCTAssertEqual(model.selectedTeamID, "G1")
        model.createPlan(teamID: "G1", title: "Nine")
        model.selectTeam(teamID: "G2")
        try await waitFor("plan files") {
            (model.plansByTeam["G1"] ?? []).contains(where: { $0.planId == "P9" })
        }
        XCTAssertFalse((model.plansByTeam["G2"] ?? []).contains(where: { $0.planId == "P9" }),
                       "captured team wins over the moved selection")
    }

    func testAddDropsLateCompletionAfterBoardSwitch() async throws {
        let model = Self.plannerModel(slowAdd: true)
        await model.load()
        XCTAssertEqual(model.selectedPlanID, "P1")
        model.add(bucketID: "b-P1", title: "New")
        model.selectPlan(planID: "P2")
        try await waitFor("P2 shows") { model.tasks.first?.taskId == "t-P2" }
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(model.tasks.map(\.taskId), ["t-P2"],
                       "late add must not land on the switched board")
    }

    func testLoadMembersDropsMembershipIDs() async throws {
        let resp = TeamMembersResponse(ok: true, teamId: "G1", members: [
            TeamMember(id: "m1", displayName: "U One", userId: "u1",
                       roles: [], isOwner: false),
            TeamMember(id: "m2", displayName: "No User", userId: nil,
                       roles: [], isOwner: false),
            TeamMember(id: "m3", displayName: "Empty User", userId: "",
                       roles: [], isOwner: true),
        ])
        let model = Self.plannerModel(members: resp)
        await model.load()
        try await waitFor("members land") { !model.members.isEmpty }
        XCTAssertEqual(model.members.map(\.id), ["u1"],
                       "rows without a user id must not gain membership ids")
        XCTAssertEqual(model.memberName("u1"), "U One")
    }
}
