// MsgS6bTests.swift — message.md Part 1 §6 High rows 4-6 regression tests:
// the single slot-conflict function (missing = unknown, unavailable
// blocks, workingElsewhere never blocks), free-busy request-context
// binding, and duplicate preferring the richer detail event.
// Public API + store; synthetic data, zero network.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS6bTests: XCTestCase {
    nonisolated static func utc() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }

    nonisolated static func day() -> Date {
        utc().date(from: DateComponents(year: 2026, month: 9, day: 29))!
    }

    nonisolated static func at(_ h: Int, _ m: Int = 0) -> Date {
        utc().date(bySettingHour: h, minute: m, second: 0, of: day())!
    }

    // MARK: - row 4: one conflict function

    /// A requested person with no returned row is unknown — never
    /// silently free. Pre-fix there was no such signal: `ranked` only
    /// saw returned rows, so a missing person read as "Everyone is free".
    func testSlotConflictsMissingPersonIsUnknown() {
        let slot = DateInterval(start: Self.at(10), duration: 3600)
        let rows = [CalendarFreeBusy(email: "a@x.example", blocks: [])]
        let (blocked, unknown) = CalendarFreeBusy.slotConflicts(
            in: slot, emails: ["a@x.example", "ghost@x.example"], rows: rows)
        XCTAssertTrue(blocked.isEmpty, "nobody blocks an empty grid")
        XCTAssertEqual(unknown, ["ghost@x.example"], "missing row = unknown, never free")
    }

    /// `unavailable` fails closed on every slot; `workingElsewhere`
    /// never blocks. Pre-fix the dragged band counted workingElsewhere
    /// as busy and treated unavailable (no blocks) as free — the exact
    /// disagreement with `Block.blocks` used by suggestions.
    func testSlotConflictsUnavailableBlocksWorkingElsewhereFree() {
        let slot = DateInterval(start: Self.at(10), duration: 3600)
        let rows = [
            CalendarFreeBusy(email: "gone@x.example", blocks: [], unavailable: true),
            CalendarFreeBusy(email: "away@x.example", blocks: [
                .init(status: "workingElsewhere", start: Self.at(9), end: Self.at(12)),
            ]),
            CalendarFreeBusy(email: "busy@x.example", blocks: [
                .init(status: "busy", start: Self.at(10), end: Self.at(11)),
            ]),
        ]
        let (blocked, unknown) = CalendarFreeBusy.slotConflicts(
            in: slot, emails: ["gone@x.example", "away@x.example", "busy@x.example"], rows: rows)
        XCTAssertEqual(Set(blocked), Set(["busy@x.example", "gone@x.example"]),
                       "busy + unavailable block; got \(blocked)")
        XCTAssertTrue(blocked.contains("gone@x.example"), "unreadable calendar blocks every slot")
        XCTAssertTrue(blocked.contains("busy@x.example"))
        XCTAssertFalse(blocked.contains("away@x.example"), "workingElsewhere never blocks")
        XCTAssertTrue(unknown.isEmpty)
    }

    /// The single function agrees with the ranking engine on covered
    /// people: suggestions and the dragged band cannot disagree.
    func testSlotConflictsMatchRankedConflicts() {
        let cal = Self.utc()
        let slot = DateInterval(start: Self.at(10), duration: 3600)
        let rows = [
            CalendarFreeBusy(email: "a@x.example", blocks: [
                .init(status: "busy", start: Self.at(10), end: Self.at(11)),
            ]),
            CalendarFreeBusy(email: "b@x.example", blocks: []),
        ]
        let ranked = CalendarFreeBusy.rankedSuggestions(
            rows, from: Self.at(8), to: Self.at(18), length: 3600, limit: 30, calendar: cal)
        let first = ranked.first { $0.slot.start == slot.start }!
        let (blocked, unknown) = CalendarFreeBusy.slotConflicts(in: slot, emails: ["a@x.example", "b@x.example"], rows: rows)
        XCTAssertEqual(Set(blocked), Set(first.conflicts), "one function, one answer")
        XCTAssertTrue(unknown.isEmpty)
        XCTAssertEqual(first.conflicts, ["a@x.example"])
    }

    // MARK: - row 4: results bound to the exact request

    /// The store records which (day, recipients) the visible rows belong
    /// to; anything else on screen is a previous request's rows (stale).
    /// Pre-fix no such binding existed: `ranked` read whatever rows a
    /// slower earlier day/people load had left behind.
    func testFreeBusyCoversExactRequest() {
        let cal = Self.utc()
        let store = CalendarWeekStore(weekStart: Self.day(), calendar: cal, localEdits: true)
        let from = cal.date(bySettingHour: 8, minute: 0, second: 0, of: Self.day())!
        let to = cal.date(bySettingHour: 18, minute: 0, second: 0, of: Self.day())!
        XCTAssertFalse(store.freeBusyCovers(["a@x.example"], from: from, to: to), "no read yet: nothing covered")
        store.loadFreeBusy(["a@x.example"], from: from, to: to)
        XCTAssertTrue(store.freeBusyCovers(["a@x.example"], from: from, to: to))
        XCTAssertTrue(store.freeBusyCovers(["A@X.EXAMPLE"], from: from, to: to), "normalized")
        let next = cal.date(byAdding: .day, value: 1, to: Self.day())!
        let nfrom = cal.date(bySettingHour: 8, minute: 0, second: 0, of: next)!
        let nto = cal.date(bySettingHour: 18, minute: 0, second: 0, of: next)!
        XCTAssertFalse(store.freeBusyCovers(["a@x.example"], from: nfrom, to: nto), "old day's rows are stale")
        XCTAssertFalse(store.freeBusyCovers(["a@x.example", "b@x.example"], from: from, to: to),
                       "old recipient set's rows are stale")
    }

    // MARK: - row 6: duplicate prefers the richer detail event

    /// Attendees and personal fields come from the re-read full event
    /// when present, not the lightweight row. Pre-fix `duplicate` took
    /// everything but the body from `m`, ignoring the fresher `d.event`.
    func testDuplicatePrefersRicherDetailEvent() {
        let row = MeetingItem(meetingId: "E", subject: "Sync",
                              start: "2026-09-28T09:30:00", end: "2026-09-28T09:45:00")
        let full = MeetingItem(meetingId: "E", subject: "Sync",
                               start: "2026-09-28T09:30:00", end: "2026-09-28T09:45:00",
                               categories: ["Red"],
                               info: CalendarEventInfo(location: "Room 1", showAs: "busy",
                                                       attendees: [
                                                           EventAttendee(name: "Ann", email: "ann@x.example",
                                                                         type: "optional"),
                                                       ],
                                                       sensitivity: "private", reminderMinutes: 15))
        let detail = CalendarEventDetail(event: full, bodyHTML: "<p>hi</p>")
        let draft = CalendarEventDraft.duplicate(of: row, detail: detail)
        XCTAssertEqual(draft.attendees.map(\.email), ["ann@x.example"], "detail's people, not the bare row's none")
        XCTAssertEqual(draft.attendees.map(\.type), ["optional"], "roles kept")
        XCTAssertEqual(draft.location, "Room 1")
        XCTAssertEqual(draft.categories, ["Red"])
        XCTAssertEqual(draft.showAs, "busy")
        XCTAssertEqual(draft.reminderMinutes, 15)
        XCTAssertEqual(draft.sensitivity, "private")
    }

    /// Without a detail read the row is still the source (existing
    /// behavior, kept as the fallback).
    func testDuplicateFallsBackToRowWithoutDetail() {
        let row = MeetingItem(meetingId: "E", subject: "Sync",
                              start: "2026-09-28T09:30:00", end: "2026-09-28T09:45:00",
                              info: CalendarEventInfo(location: "Room 0",
                                                      attendees: [EventAttendee(name: "Bob", email: "bob@x.example")]))
        let draft = CalendarEventDraft.duplicate(of: row, detail: nil)
        XCTAssertEqual(draft.attendees.map(\.email), ["bob@x.example"])
        XCTAssertEqual(draft.location, "Room 0")
    }
}
