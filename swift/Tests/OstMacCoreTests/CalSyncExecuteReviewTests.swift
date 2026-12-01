// CalSyncExecuteReviewTests.swift — review-cal1 C1 execution reauth + C2 partial checkpoints regression tests (synthetic data only).
import XCTest
@testable import OstMacCore

final class CalSyncExecuteReviewTests: XCTestCase {
    private let upn = "tester@example.com"
    private let now = Date(timeIntervalSince1970: 1_789_000_000)

    private func config(_ mutate: (inout CalSyncConfig) -> Void = { _ in }) -> CalSyncConfig {
        var c = CalSyncConfig(targetUPN: upn)
        mutate(&c)
        return c
    }

    private var utc: TimeZone { TimeZone(identifier: "UTC")! }

    private func wall(_ date: Date) -> String {
        CalendarTime.wallClock(date, in: utc)
    }

    private func deltaPage() -> CalDeltaPage {
        CalDeltaPage(
            events: [
                GraphDeltaEvent(
                    id: "g1", subject: "Standup",
                    start: "2026-09-28T09:00:00", end: "2026-09-28T09:15:00",
                    updatedAt: "2026-09-26T10:00:00"),
                GraphDeltaEvent(id: "g-gone", deleted: true),
            ],
            deltaLink: "dl-1")
    }

    func testExecuteRefusesReboundSink() throws {
        var c = config()
        c.dryRun = false; c.liveWritesEnabled = true
        let plan = try CalSyncPlanner.planInbound(
            delta: deltaPage(), knownGraphIDs: [], config: c,
            accountUPN: upn, now: now)
        let ek = MockEKSink(boundAccountUPN: "intruder@evil.com")
        let gr = MockGraphSink(boundAccountUPN: upn)
        XCTAssertThrowsError(try CalSyncExecutor.execute(
            plan: plan, config: c, ekSink: ek, graphSink: gr,
            now: now))
        XCTAssertEqual(ek.calls.count, 0)
        XCTAssertEqual(gr.calls.count, 0)
    }

    func testExecuteRefusesDeletesDisabledAfterPlanning() throws {
        var c = config()
        c.dryRun = false; c.liveWritesEnabled = true
        c.deletionPropagationEnabled = true
        // g-gone is a verified mirror here: unknown ids are held, never
        // planned (msg-s6c row 9).
        let plan = try CalSyncPlanner.planInbound(
            delta: deltaPage(), knownGraphIDs: ["g1", "g-gone"], config: c,
            accountUPN: upn, now: now)
        XCTAssertTrue(plan.ekOps.contains { $0.isDelete })
        var off = c
        off.deletionPropagationEnabled = false
        let ek = MockEKSink(boundAccountUPN: upn)
        let gr = MockGraphSink(boundAccountUPN: upn)
        XCTAssertThrowsError(try CalSyncExecutor.execute(
            plan: plan, config: off, ekSink: ek, graphSink: gr,
            now: now)) { err in
            XCTAssertEqual(err as? CalSyncError, .deletesDisabled)
        }
        XCTAssertEqual(ek.calls.count, 0)
        XCTAssertEqual(gr.calls.count, 0)
    }

    func testPartialGraphFailureReportsEKCheckpoint() throws {
        struct Boom: Error {}
        var c = config()
        c.dryRun = false; c.liveWritesEnabled = true
        let plan = try CalSyncPlanner.planBidirectional(
            delta: CalDeltaPage(events: [GraphDeltaEvent(
                id: "g1", subject: "S",
                start: wall(now.addingTimeInterval(86_400)),
                end: wall(now.addingTimeInterval(90_000)))]),
            knownGraphIDs: [],
            localChanges: [EKEventChange(localID: "l2", subject: "New")],
            config: c, accountUPN: upn, now: now)
        XCTAssertEqual(plan.ekOps.count, 1)
        XCTAssertEqual(plan.graphOps.count, 1)
        let ek = MockEKSink(boundAccountUPN: upn)
        let gr = MockGraphSink(error: Boom(), boundAccountUPN: upn)
        XCTAssertThrowsError(try CalSyncExecutor.execute(
            plan: plan, config: c, ekSink: ek, graphSink: gr,
            now: now)) { err in
            XCTAssertEqual(
                err as? CalSyncError,
                .partialExecution(ekApplied: 1, graphApplied: 0, side: "Graph"))
        }
        XCTAssertEqual(ek.calls.count, 1, "EK side confirmed before Graph failed")
        XCTAssertEqual(gr.calls.count, 1, "Graph side was attempted")
    }

    func testEKFailureSkipsGraphSide() throws {
        struct Boom: Error {}
        var c = config()
        c.dryRun = false; c.liveWritesEnabled = true
        let plan = try CalSyncPlanner.planInbound(
            delta: deltaPage(), knownGraphIDs: [], config: c,
            accountUPN: upn, now: now)
        let ek = MockEKSink(error: Boom(), boundAccountUPN: upn)
        let gr = MockGraphSink(boundAccountUPN: upn)
        XCTAssertThrowsError(try CalSyncExecutor.execute(
            plan: plan, config: c, ekSink: ek, graphSink: gr,
            now: now)) { err in
            XCTAssertEqual(
                err as? CalSyncError,
                .partialExecution(ekApplied: 0, graphApplied: 0, side: "EK"))
        }
        XCTAssertEqual(gr.calls.count, 0)
    }

    func testExecuteRefusesChangedAllowlist() throws {
        var c = config()
        c.dryRun = false; c.liveWritesEnabled = true
        let plan = try CalSyncPlanner.planInbound(
            delta: deltaPage(), knownGraphIDs: [], config: c,
            accountUPN: upn, now: now)
        var denied = c
        denied.targetUPN = "other@example.com"
        let ek = MockEKSink(boundAccountUPN: upn)
        let gr = MockGraphSink(boundAccountUPN: upn)
        XCTAssertThrowsError(try CalSyncExecutor.execute(
            plan: plan, config: denied, ekSink: ek, graphSink: gr,
            now: now)) { err in
            XCTAssertTrue(err is CalSyncError)
        }
        XCTAssertEqual(ek.calls.count, 0)
        XCTAssertEqual(gr.calls.count, 0)
    }

    func testExecuteRefusesNarrowedWindow() throws {
        var c = config()
        c.dryRun = false; c.liveWritesEnabled = true
        let plan = try CalSyncPlanner.planInbound(
            delta: deltaPage(), knownGraphIDs: [], config: c,
            accountUPN: upn, now: now)
        XCTAssertEqual(plan.window.radiusDays, 30)
        var narrow = c
        narrow.windowDays = 14
        let ek = MockEKSink(boundAccountUPN: upn)
        let gr = MockGraphSink(boundAccountUPN: upn)
        XCTAssertThrowsError(try CalSyncExecutor.execute(
            plan: plan, config: narrow, ekSink: ek, graphSink: gr,
            now: now)) { err in
            XCTAssertEqual(
                err as? CalSyncError,
                .windowTooLarge(requestedDays: 30, maxDays: 14))
        }
        XCTAssertEqual(ek.calls.count, 0)
        XCTAssertEqual(gr.calls.count, 0)
    }

    func testEmptyOpListsSkipSinks() throws {
        var c = config()
        c.dryRun = false; c.liveWritesEnabled = true
        // Inbound-only plan: Graph side idle.
        let plan = try CalSyncPlanner.planInbound(
            delta: deltaPage(), knownGraphIDs: [], config: c,
            accountUPN: upn, now: now)
        XCTAssertTrue(plan.graphOps.isEmpty)
        let ek = MockEKSink(boundAccountUPN: upn)
        let gr = MockGraphSink(boundAccountUPN: upn)
        let receipt = try CalSyncExecutor.execute(
            plan: plan, config: c, ekSink: ek, graphSink: gr, now: now)
        XCTAssertFalse(receipt.dryRun)
        XCTAssertEqual(ek.calls.count, 1)
        XCTAssertEqual(gr.calls.count, 0, "idle side makes zero sink calls")
    }
}
