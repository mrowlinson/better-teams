// CalendarRestoreReviewTests.swift — review-cal1 C4 regression tests:
// a failing personal edit / remove restores only its own row, never a
// concurrent unrelated edit. Synthetic data, stub runners.
//
// Concurrency shape (deterministic): A's runner signals when A's
// optimistic prefix has run, the test then lands B's edit to
// completion, and only then lets A's write fail. Base code restores
// whole collections here, erasing B; the fix restores per-entity.
import XCTest
@testable import OstMacCore

@MainActor
final class CalendarRestoreReviewTests: XCTestCase {
    private func store(
        rows: [MeetingItem],
        update: @escaping @Sendable (String, CalendarEventPatch) throws -> MeetingItem,
        remove: @escaping @Sendable (String) throws -> Void
    ) -> CalendarWeekStore {
        CalendarWeekStore(
            weekFetcher: { _ in CalWeekResponse(ok: true, weekStart: 0, days: 7, meetings: rows) },
            runners: CalendarRunners(
                detail: { _ in throw CoreCallError.failed("x") }, respond: { _, _ in },
                update: update,
                meetNow: { _ in throw CoreCallError.failed("x") },
                remove: remove))
    }

    func testPersonalFailurePreservesConcurrentEdit() async {
        let rowA = MeetingItem(meetingId: "A", subject: "A", info: CalendarEventInfo())
        let rowB = MeetingItem(meetingId: "B", subject: "B", info: CalendarEventInfo())
        let aStarted = LockedBox(false)
        let store = store(
            rows: [rowA, rowB],
            update: { id, patch in
                if id == "A" {
                    aStarted.value = true
                    Thread.sleep(forTimeInterval: 0.3)
                    throw CoreCallError.failed("calendar: HTTP 500 (boom)")
                }
                return patch.applied(to: id == "B" ? rowB : rowA)
            },
            remove: { _ in throw CoreCallError.failed("x") })
        await store.load()
        let taskA = Task { await store.setPersonal(rowA, CalendarEventPatch(showAs: "free")) }
        let sawPrefix = await TestWait.until { aStarted.value }
        XCTAssertTrue(sawPrefix)
        // B's edit lands while A's write is in flight.
        let okB = await store.setPersonal(rowB, CalendarEventPatch(showAs: "busy"))
        XCTAssertTrue(okB)
        let failedResult = await taskA.value
        XCTAssertFalse(failedResult)
        XCTAssertNil(store.row(id: "A")?.info?.showAs, "A rolled back")
        XCTAssertEqual(store.row(id: "B")?.info?.showAs, "busy", "B's edit survives A's failure")
        XCTAssertNotNil(store.personalError)
    }

    func testRemoveFailurePreservesConcurrentEdit() async {
        let rowA = MeetingItem(meetingId: "A", subject: "A", info: CalendarEventInfo())
        let rowB = MeetingItem(meetingId: "B", subject: "B", info: CalendarEventInfo())
        let aStarted = LockedBox(false)
        let store = store(
            rows: [rowA, rowB],
            update: { id, patch in patch.applied(to: id == "B" ? rowB : rowA) },
            remove: { _ in
                aStarted.value = true
                Thread.sleep(forTimeInterval: 0.3)
                throw CoreCallError.failed("calendar: HTTP 404 (gone)")
            })
        await store.load()
        // removeFromCalendar prefixes inline, so A's optimistic removal
        // is already down before B's edit lands.
        store.removeFromCalendar(rowA, decline: false)
        XCTAssertNil(store.meetings.first { $0.id == "A" }, "optimistic removal")
        let sawPrefix = await TestWait.until { aStarted.value }
        XCTAssertTrue(sawPrefix)
        let okB = await store.setPersonal(rowB, CalendarEventPatch(showAs: "busy"))
        XCTAssertTrue(okB)
        let done = await TestWait.until { store.removeError != nil }
        XCTAssertTrue(done)
        XCTAssertNotNil(store.meetings.first { $0.id == "A" }, "A comes back")
        XCTAssertEqual(store.row(id: "B")?.info?.showAs, "busy", "B's edit survives A's failure")
    }
}
