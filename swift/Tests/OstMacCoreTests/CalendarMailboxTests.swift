// CalendarMailboxTests.swift — msg-b05 B10: calendar writes are bound to
// the mailbox that initiated them and never to an overlaid (read-only)
// calendar. Zero live network (stub runners).
import XCTest

@testable import OstMacCore

/// Controllable stub behavior across @Sendable test runners.
final class MailboxStubBox: @unchecked Sendable {
    let lock = NSLock()
    var updateCalls = 0
    var updateDelay: TimeInterval = 0
    var updateError: Error?
    /// Per-call server read-backs for the newest-wins test.
    var personalReplies: [MeetingItem] = []
    var createDelay: TimeInterval = 0
    var createdRow: MeetingItem?
    var removeCalls: [String] = []
    var respondDelay: TimeInterval = 0
    var respondError: Error?
    var overlayRows: [String: [MeetingItem]] = [:]
}

private func mailboxMeeting(id: String, subject: String, organizer: Bool,
                            response: RSVPResponse = .none) -> MeetingItem {
    MeetingItem(meetingId: id, subject: subject,
                isOrganizer: organizer,
                info: CalendarEventInfo(myResponse: response))
}

@MainActor
final class CalendarMailboxTests: XCTestCase {
    static func store(_ box: MailboxStubBox) -> CalendarWeekStore {
        CalendarWeekStore(
            weekFetcher: { _ in CalWeekResponse(ok: true, weekStart: 0, days: 7, meetings: []) },
            runners: CalendarRunners(
                detail: { _ in throw CoreCallError.failed("x") },
                respond: { _, _ in
                    if box.respondDelay > 0 { Thread.sleep(forTimeInterval: box.respondDelay) }
                    if let e = box.respondError { throw e }
                },
                update: { id, _ in
                    box.lock.lock()
                    box.updateCalls += 1
                    let n = box.updateCalls
                    let delay = box.updateDelay
                    box.lock.unlock()
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    if let e = box.updateError { throw e }
                    if n <= box.personalReplies.count { return box.personalReplies[n - 1] }
                    return mailboxMeeting(id: id, subject: "server-\(n)", organizer: true)
                },
                meetNow: { _ in throw CoreCallError.failed("x") },
                forward: { _, _, _ in },
                remove: { id in
                    box.lock.lock()
                    box.removeCalls.append(id)
                    box.lock.unlock()
                },
                schedule: { emails, _, _ in emails.map { CalendarFreeBusy(email: $0, blocks: []) } },
                categories: { [] },
                create: { _ in
                    if box.createDelay > 0 { Thread.sleep(forTimeInterval: box.createDelay) }
                    guard let row = box.createdRow else { throw CoreCallError.failed("no stub row") }
                    return row
                },
                calendars: { [CalendarFeed(id: "x", name: "Other")] },
                calendarRange: { id, _, _ in box.overlayRows[id] ?? [] }))
    }

    /// Plant one overlay row and return the store showing it.
    static func overlaid(_ box: MailboxStubBox, row: MeetingItem) async -> CalendarWeekStore {
        let store = store(box)
        box.overlayRows = ["x": [row]]
        store.accountID = "A"
        store.loadCalendars()
        let ok = await TestWait.until { !store.calendarsLoading }
        XCTAssertTrue(ok, "calendars list lands")
        store.overlayIDs.insert("x")
        store.refreshOverlay()
        let landed = await TestWait.until { store.overlayMeetings["x"]?.count == 1 }
        XCTAssertTrue(landed, "overlay row lands")
        return store
    }

    // MARK: overlay guard

    func testUpdateRefusesOverlayRow() async {
        let box = MailboxStubBox()
        let over = mailboxMeeting(id: "ev-over", subject: "Other calendar", organizer: true)
        let store = await Self.overlaid(box, row: over)
        let ok = await store.update(over, patch: CalendarEventPatch(subject: "Hacked"))
        XCTAssertFalse(ok, "organizer write to an overlaid row must be refused")
        XCTAssertEqual(box.updateCalls, 0, "refused write must never reach the runner")
        XCTAssertEqual(store.updateError, CalendarWeekStore.readOnlyOverlayMessage)
    }

    func testEventMoreMenuEquivalentPathsRefused() async {
        // The window-toolbar More menu routes personal fields through
        // setPersonal; the store refuses those on overlay rows too.
        let box = MailboxStubBox()
        let over = mailboxMeeting(id: "ev-over", subject: "Other calendar", organizer: false)
        let store = await Self.overlaid(box, row: over)
        let ok = await store.setPersonal(over, CalendarEventPatch(showAs: "free"))
        XCTAssertFalse(ok, "personal write to an overlaid row must be refused")
        XCTAssertEqual(box.updateCalls, 0, "refused write must never reach the runner")
    }

    // MARK: initiation binding

    func testUpdateErrorNotAppliedAfterSwitch() async {
        let box = MailboxStubBox()
        box.updateDelay = 0.4
        box.updateError = CoreCallError.failed("boom")
        let store = Self.store(box)
        let row = mailboxMeeting(id: "ev-1", subject: "Mine", organizer: true)
        store.accountID = "A"
        store.meetings = [row]
        let task = Task { await store.update(row, patch: CalendarEventPatch(subject: "New")) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        store.accountID = "B"
        let ok = await task.value
        XCTAssertFalse(ok, "stale write must report failure, not success")
        XCTAssertNil(store.updateError, "A's failure must not surface under B")
    }

    func testCreateDroppedAndCompensatedOnSwitch() async {
        let box = MailboxStubBox()
        box.createDelay = 0.4
        box.createdRow = mailboxMeeting(id: "new-1", subject: "Created", organizer: true)
        let store = Self.store(box)
        store.accountID = "A"
        let draft = CalendarEventDraft(subject: "New", start: Date(),
                                      end: Date().addingTimeInterval(3600))
        let task = Task { await store.create(draft) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        store.accountID = "B"
        let row = await task.value
        XCTAssertNil(row, "stale create must not hand back A's row under B")
        XCTAssertTrue(store.meetings.isEmpty, "A's created row must not land in B's grid")
        let compensated = await TestWait.until { !box.removeCalls.isEmpty }
        XCTAssertTrue(compensated, "stale create must be compensated server-side")
        XCTAssertEqual(box.removeCalls, ["new-1"])
    }

    func testSetPersonalNewestWins() async {
        let box = MailboxStubBox()
        box.updateDelay = 0.5
        let base = mailboxMeeting(id: "ev-1", subject: "Base", organizer: false,
                                  response: .accepted)
        box.personalReplies = [
            mailboxMeeting(id: "ev-1", subject: "S1", organizer: false, response: .accepted),
            mailboxMeeting(id: "ev-1", subject: "S2", organizer: false, response: .accepted),
        ]
        let store = Self.store(box)
        store.accountID = "A"
        store.meetings = [base]
        box.updateDelay = 0.5
        let first = Task { await store.setPersonal(base, CalendarEventPatch(showAs: "free")) }
        // Let the first op initiate (and block in its slow runner), then
        // issue the newer op with a fast runner.
        try? await Task.sleep(nanoseconds: 100_000_000)
        box.updateDelay = 0
        let secondOK = await store.setPersonal(base, CalendarEventPatch(reminderMinutes: 5))
        let firstOK = await first.value
        XCTAssertTrue(secondOK && firstOK, "both server writes landed")
        let shown = store.meetings.first { $0.id == "ev-1" }?.subject
        XCTAssertEqual(shown, "S2", "the stale first response must not overwrite the newer one")
    }

    func testRespondFailureAfterSwitchKeepsNewRows() async {
        let box = MailboxStubBox()
        box.respondDelay = 0.4
        box.respondError = CoreCallError.failed("nope")
        let store = Self.store(box)
        store.accountID = "A"
        let aRow = mailboxMeeting(id: "ev-a", subject: "A's", organizer: false)
        store.meetings = [aRow]
        let task = Task { store.respond(to: aRow, .accept) }
        // Wait for the op to actually start (respond() is sync-starter
        // with an async body): otherwise the assertions below race the
        // inner runner and pass vacuously.
        let started = await TestWait.until { store.respondingID != nil }
        XCTAssertTrue(started, "respond op started")
        // B's refresh lands while A's failure is in flight.
        store.accountID = "B"
        let bRow = mailboxMeeting(id: "ev-b", subject: "B's", organizer: false)
        store.meetings = [bRow]
        let settled = await TestWait.until { store.respondingID == nil }
        XCTAssertTrue(settled, "respond op settled")
        await task.value
        XCTAssertEqual(store.meetings.map(\.id), ["ev-b"],
                       "A's failure must not restore A's snapshot over B's rows")
        XCTAssertNil(store.rsvpError, "A's failure must not surface under B")
    }

    // MARK: overlay clear

    func testSetOverlayOffDropsCachedDetails() async {
        let box = MailboxStubBox()
        let over = mailboxMeeting(id: "ev-over", subject: "Other calendar", organizer: false)
        let store = await Self.overlaid(box, row: over)
        store.loadDetail(id: "ev-over")
        XCTAssertNotNil(store.details["ev-over"], "overlay detail cached from the row")
        store.setOverlay(id: "x", on: false)
        XCTAssertNil(store.details["ev-over"],
                     "clearing the overlay must drop its cached details, never leave them writable")
        XCTAssertNil(store.overlayMeetings["x"])
    }
}
