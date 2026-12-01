// MsgS2cRemindersTests.swift — msg-s2c lane: regression tests for
// message.md Part 1 §2 High row 10 (MeetingReminders reconcile,
// account namespacing, instant scheduling).
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgS2cRemindersTests: XCTestCase {
    private func item(
        _ id: String, online: Bool = true, join: Bool = true,
        utcStart: String? = "2026-09-28T14:00:00Z", wallStart: String? = nil
    ) -> MeetingItem {
        MeetingItem(
            meetingId: id, subject: "S-\(id)", start: wallStart,
            joinURL: join ? "https://teams.example/join" : nil,
            isOnline: online, utcStart: utcStart)
    }

    // Row 10: the plan is account-namespaced, fires by the UTC instant
    // (not the wall reparse), and drops ineligible rows.
    func testPlanNamespacesAndFiresByInstant() {
        let start = CalendarTime.instant("2026-09-28T14:00:00Z")!
        let now = start.addingTimeInterval(-3600)
        let list = [
            item("m1"),
            item("m2", online: false), // offline: no reminder
            item("m3", join: false), // no join link: no reminder
            item("m4", utcStart: "2020-01-01T00:00:00Z"), // past: no reminder
        ]
        let plan = MeetingReminders.plan(list, now: now, accountID: "a1")
        XCTAssertEqual(Set(plan.keys), ["meeting-a1-m1"])
        XCTAssertEqual(plan["meeting-a1-m1"]?.1, start.addingTimeInterval(-300))
        // No owner, no schedule.
        XCTAssertTrue(MeetingReminders.plan(list, now: now, accountID: nil).isEmpty)
        // A second account never shares the first account's ids.
        XCTAssertEqual(Set(MeetingReminders.plan(list, now: now, accountID: "a2").keys), ["meeting-a2-m1"])
    }

    // Row 10: without a UTC instant the localized wall string still
    // schedules (same instant the Calendar grid shows).
    func testPlanFallsBackToWallStart() {
        let wall = "2026-09-28T14:00:00"
        let start = CalendarFormat.date(wall)!
        let now = start.addingTimeInterval(-3600)
        let plan = MeetingReminders.plan(
            [item("w1", utcStart: nil, wallStart: wall)], now: now, accountID: "a")
        XCTAssertEqual(plan["meeting-a-w1"]?.1, start.addingTimeInterval(-300))
    }

    // Row 10: reconcile removes our stale ids (moved/cancelled meetings,
    // sign-out, previous-process survivors), keeps foreign categories,
    // and adds only what the center lacks within the free room.
    func testReconcileWithdrawsStaleAddsMissing() {
        let planned: Set<String> = ["meeting-a-m1", "meeting-a-m2"]
        let pending = ["meeting-a-m1", "meeting-a-m0", "OM_MESSAGE-x"]
        let (remove, add) = MeetingReminders.reconcile(
            planned: planned, pending: pending, room: 64)
        XCTAssertEqual(remove, ["meeting-a-m0"])
        XCTAssertEqual(add, ["meeting-a-m2"])
        // No room: nothing added, stale still withdrawn.
        let (remove2, add2) = MeetingReminders.reconcile(
            planned: planned, pending: pending, room: 0)
        XCTAssertEqual(remove2, ["meeting-a-m0"])
        XCTAssertTrue(add2.isEmpty)
    }

    // Row 10: the plan never exceeds the center's capacity, nearest first.
    func testPlanCapsToNearest() {
        let base = CalendarTime.instant("2026-09-28T14:00:00Z")!
        let now = base.addingTimeInterval(-3600)
        let list = (0..<70).map { i in
            item("c\(i)", utcStart: TeamsTimeString(base.addingTimeInterval(Double(i * 60))))
        }
        let plan = MeetingReminders.plan(list, now: now, accountID: "a")
        XCTAssertEqual(plan.count, MeetingReminders.pendingCap)
        XCTAssertNil(plan["meeting-a-c69"], "the farthest meeting drops first")
        XCTAssertNotNil(plan["meeting-a-c0"])
    }
}

/// UTC instant → Graph-style `Z` stamp for fixtures.
private func TeamsTimeString(_ d: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
    return f.string(from: d)
}
