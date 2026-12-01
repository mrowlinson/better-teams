// CalSyncPlanReviewTests.swift — review-cal1 C1 window-filter + C2 log/skip regression tests (synthetic data only).
import XCTest
@testable import OstMacCore

final class CalSyncPlanReviewTests: XCTestCase {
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

    func testOutOfWindowEventsDroppedInbound() throws {
        let page = CalDeltaPage(events: [
            GraphDeltaEvent(
                id: "inside", subject: "Near",
                start: wall(now.addingTimeInterval(86_400)),
                end: wall(now.addingTimeInterval(90_000))),
            GraphDeltaEvent(
                id: "future", subject: "Far",
                start: wall(now.addingTimeInterval(60 * 86_400)),
                end: wall(now.addingTimeInterval(60 * 86_400 + 3_600))),
            GraphDeltaEvent(
                id: "past", subject: "Old",
                start: wall(now.addingTimeInterval(-60 * 86_400)),
                end: wall(now.addingTimeInterval(-60 * 86_400 + 3_600))),
        ])
        let plan = try CalSyncPlanner.planInbound(
            delta: page, knownGraphIDs: [], config: config(),
            accountUPN: upn, now: now)
        XCTAssertTrue(plan.ekOps.contains {
            if case .create("inside", _, _, _) = $0 { return true }
            return false
        })
        XCTAssertFalse(plan.ekOps.contains { $0.graphID == "future" })
        XCTAssertFalse(plan.ekOps.contains { $0.graphID == "past" })
        XCTAssertTrue(plan.log.contains { $0.kind == "out-of-window" })
    }

    func testOutOfWindowChangesDroppedOutbound() throws {
        let plan = try CalSyncPlanner.planOutbound(
            changes: [
                EKEventChange(
                    localID: "l1",
                    start: wall(now.addingTimeInterval(86_400)),
                    end: wall(now.addingTimeInterval(90_000))),
                EKEventChange(
                    localID: "l2",
                    start: wall(now.addingTimeInterval(60 * 86_400)),
                    end: wall(now.addingTimeInterval(60 * 86_400 + 3_600))),
            ],
            config: config(), accountUPN: upn, now: now)
        XCTAssertTrue(plan.graphOps.contains {
            if case .create("l1", _, _, _) = $0 { return true }
            return false
        })
        XCTAssertFalse(plan.graphOps.contains {
            if case .create("l2", _, _, _) = $0 { return true }
            return false
        })
    }

    func testUndatedEventsKeptWithProvenance() throws {
        let page = CalDeltaPage(events: [GraphDeltaEvent(id: "nodates")])
        let plan = try CalSyncPlanner.planInbound(
            delta: page, knownGraphIDs: [], config: config(),
            accountUPN: upn, now: now)
        XCTAssertTrue(plan.ekOps.contains { $0.graphID == "nodates" })
        XCTAssertTrue(plan.log.contains { $0.kind == "undated" })
    }



    func testCheckpointTokenRedactedFromLogs() throws {
        let plan = try CalSyncPlanner.planInbound(
            delta: deltaPage(), knownGraphIDs: [], config: config(),
            accountUPN: upn, now: now)
        XCTAssertTrue(plan.log.contains { $0.kind == "checkpoint" })
        XCTAssertFalse(plan.log.contains { $0.detail.contains("dl-1") })
    }

    // MARK: - C2: delta apply + partial checkpoints


    func testDeltaApplyPreservesMissingFields() {
        let cached = [MeetingItem(
            meetingId: "g1", subject: "Cached", start: "2026-09-28T09:00:00",
            end: "2026-09-28T09:15:00", joinURL: "https://x",
            isAllDay: true, utcStart: "2026-09-28T09:00:00",
            info: CalendarEventInfo())]
        let (merged, applied, dropped) = CalDeltaApply.apply(
            cached: cached,
            delta: CalDeltaPage(events: [GraphDeltaEvent(id: "g1")]))
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(dropped, 0)
        let row = try? XCTUnwrap(merged.first { $0.meetingId == "g1" })
        XCTAssertEqual(row?.subject, "Cached")
        XCTAssertEqual(row?.start, "2026-09-28T09:00:00")
        XCTAssertEqual(row?.end, "2026-09-28T09:15:00")
        XCTAssertEqual(row?.joinURL, "https://x")
        XCTAssertEqual(row?.isAllDay, true)
        XCTAssertEqual(row?.utcStart, "2026-09-28T09:00:00")
        XCTAssertNotNil(row?.info)
    }

    func testDeltaApplySuppliedFieldsPatchThrough() {
        let cached = [MeetingItem(
            meetingId: "g1", subject: "Cached", start: "2026-09-28T09:00:00")]
        // Supplied empty subject = explicitly cleared, not absent.
        let (merged, _, _) = CalDeltaApply.apply(
            cached: cached,
            delta: CalDeltaPage(events: [GraphDeltaEvent(
                id: "g1", subject: "",
                start: "2026-09-28T10:00:00")]))
        let row = try? XCTUnwrap(merged.first { $0.meetingId == "g1" })
        XCTAssertEqual(row?.subject, "")
        XCTAssertEqual(row?.start, "2026-09-28T10:00:00")
        XCTAssertNil(row?.end, "absent end stays absent")
    }

    func testConflictLogCarriesBothTimestamps() throws {
        let plan = try CalSyncPlanner.planBidirectional(
            delta: CalDeltaPage(events: [GraphDeltaEvent(
                id: "g1", subject: "Teams",
                updatedAt: "2026-09-26T10:00:00")]),
            knownGraphIDs: ["g1"],
            localChanges: [EKEventChange(
                localID: "l1", graphID: "g1", subject: "Local",
                updatedAt: "2026-09-26T09:00:00")],
            config: config(), accountUPN: upn, now: now)
        let entry = try XCTUnwrap(plan.log.first {
            $0.kind == "conflict-teams-wins"
        })
        XCTAssertTrue(entry.detail.contains("2026-09-26T10:00:00"))
        XCTAssertTrue(entry.detail.contains("2026-09-26T09:00:00"))
    }
}
