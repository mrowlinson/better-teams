// MsgS6bUITests.swift — message.md Part 1 §6 High rows 5-6 UI regression
// tests: roomPatch dedupes by normalized address (re-adding a booked
// room is a no-op) and the scheduler preserves the actual duration with
// an explicit custom length tag. Synthetic fixtures, zero network.
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class MsgS6bUITests: XCTestCase {
    private func roomEvent() -> MeetingItem {
        MeetingItem(meetingId: "E", subject: "Sync",
                    start: "2026-09-28T09:30:00", end: "2026-09-28T10:00:00",
                    info: CalendarEventInfo(
                        location: "Board Room",
                        attendees: [
                            EventAttendee(name: "Ann", email: "ann@x.example", type: "required"),
                            EventAttendee(name: "Room 5", email: "r5@x.example", type: "resource"),
                        ]))
    }

    /// Re-booking the same room (by address, any case) changes nothing:
    /// one resource entry, people/roles preserved, location not doubled.
    /// Pre-fix the room was appended unconditionally, so booking twice
    /// sent a duplicated replacement attendee list.
    func testRoomPatchDedupesRoomAddress() {
        let event = roomEvent()
        let patch = CalendarDetailsText.roomPatch(event, name: "Room 5", address: "R5@x.example")
        let attendees = try! XCTUnwrap(patch.attendees)
        XCTAssertEqual(attendees.count, 2, "re-add is a no-op: \(attendees.map(\.email))")
        XCTAssertEqual(attendees.filter(\.isRoom).map(\.email), ["r5@x.example"])
        XCTAssertEqual(attendees.first?.email, "ann@x.example", "people preserved in order")
        XCTAssertEqual(attendees.first?.type, "required", "roles preserved")
        XCTAssertEqual(patch.location, "Board Room; Room 5", "location joined once")
        // And a location that already names the room is not doubled.
        let located = MeetingItem(meetingId: "L", subject: "S",
                                  start: "2026-09-28T09:30:00", end: "2026-09-28T10:00:00",
                                  info: CalendarEventInfo(location: "Board Room; Room 5"))
        let again = CalendarDetailsText.roomPatch(located, name: "Room 5", address: "other@x.example")
        XCTAssertEqual(again.location, "Board Room; Room 5", "named room is not appended again")
    }

    /// A new room still joins location + attendees as a resource, with
    /// the organizer pseudo-entry excluded from the replacement list.
    func testRoomPatchAddsNewRoom() {
        let patch = CalendarDetailsText.roomPatch(roomEvent(), name: "Room 6", address: "r6@x.example")
        XCTAssertEqual(patch.location, "Board Room; Room 6")
        XCTAssertEqual(patch.attendees?.last?.type, "resource")
        XCTAssertEqual(patch.attendees?.last?.email, "r6@x.example")
        XCTAssertFalse(patch.attendees?.contains { $0.response == .organizer } ?? true)
    }

    /// The assistant opens with the event's actual length: 15 minutes
    /// stays 15 (pre-fix `max(30, …)` silently made it 30), a 20-minute
    /// meeting keeps 20, and all-day seeds a 60-minute new-meeting length.
    func testInitialMinutesPreservesActualDuration() {
        let base = Date(timeIntervalSince1970: 1_790_553_600)
        XCTAssertEqual(SchedulingAssistantSheet.initialMinutes(
            start: base, end: base.addingTimeInterval(900), isAllDay: false), 15)
        XCTAssertEqual(SchedulingAssistantSheet.initialMinutes(
            start: base, end: base.addingTimeInterval(1200), isAllDay: false), 20)
        XCTAssertEqual(SchedulingAssistantSheet.initialMinutes(
            start: base, end: base.addingTimeInterval(3600), isAllDay: false), 60)
        XCTAssertEqual(SchedulingAssistantSheet.initialMinutes(
            start: base, end: base.addingTimeInterval(86_400), isAllDay: true), 60)
    }

    /// Arbitrary lengths get an explicit picker tag instead of showing
    /// no selection while behaving as another length.
    func testLengthOptionsCarryCustomTag() {
        XCTAssertEqual(SchedulingAssistantSheet.lengthOptions(minutes: 30).map(\.minutes),
                       SchedulingAssistantSheet.lengths.map(\.minutes), "standard: no extra tag")
        let custom = SchedulingAssistantSheet.lengthOptions(minutes: 20).map(\.minutes)
        XCTAssertTrue(custom.contains(20), "the meeting's own length is offered")
        XCTAssertEqual(custom, custom.sorted(), "tags stay ordered")
        XCTAssertEqual(custom.count, SchedulingAssistantSheet.lengths.count + 1)
    }
}
