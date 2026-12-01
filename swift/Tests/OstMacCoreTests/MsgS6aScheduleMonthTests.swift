// MsgS6aScheduleMonthTests — message.md Part 1 §6 High rows 1-3
// (lane msg-s6a): schedule upserts over its actual range (never the
// shown week regardless of date), partial create/post is explicit with
// a post-only retry, an in-flight create can't double, and the create
// carries an idempotency key; cancel drops every copy of the
// occurrence/master; respond rolls back per-entity and covers the
// signed-in attendee row; month grids track the requested month,
// completeness and per-week freshness separately (last complete month
// kept, explicit partial + retry, missing weeks never painted empty).
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS6aScheduleMonthTests: XCTestCase {
    // MARK: - Fixtures

    nonisolated static func utcMonday() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.firstWeekday = 2
        return cal
    }

    nonisolated static func monday() -> Date {
        Date(timeIntervalSince1970: 1_790_553_600) // Mon 2026-09-28 00:00 UTC
    }

    nonisolated static func emptyWeeks() -> CalendarWeekStore.WeekFetcher {
        { _ in CalWeekResponse(ok: true, weekStart: 0, days: 7, meetings: []) }
    }

    nonisolated static func row(
        _ id: String, start: String = "2026-09-29T10:00:00",
        end: String = "2026-09-29T10:30:00",
        organizer: Bool = true, info: CalendarEventInfo? = nil
    ) -> MeetingItem {
        MeetingItem(meetingId: id, subject: "S\(id)", start: start, end: end,
                    isOrganizer: organizer, isOnline: true, info: info)
    }

    nonisolated static func occurrence(_ id: String, master: String) -> MeetingItem {
        row(id, info: CalendarEventInfo(kind: .occurrence, seriesMasterID: master))
    }

    final class Box: @unchecked Sendable {
        var calls = 0
        var keys: [String] = []
        var failPost = true
    }

    final class FailBox: @unchecked Sendable {
        var keys: Set<Int64> = []
    }

    final class Count: @unchecked Sendable { var n = 0 }

    func waitFor(_ what: String, _ cond: @escaping () -> Bool) async {
        if await TestWait.until(cond) { return }
        XCTFail("timed out waiting for \(what)")
    }

    // MARK: - Row 1: schedule

    /// An out-of-range create never lands in the shown week; it upserts
    /// into its actual week's cache entry instead.
    func testScheduleOutOfRangeSkipsShownWeek() async {
        let cal = Self.utcMonday()
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: cal,
            weekFetcher: Self.emptyWeeks(),
            scheduleRunner: { _, _, _, _, _, _ in
                CalEventResult(ok: true, event: Self.row(
                    "NX", start: "2026-10-06T10:00:00", end: "2026-10-06T10:30:00"))
            })
        await store.load()
        XCTAssertTrue(store.meetings.isEmpty)
        // The actual week is cached (as a fresh browse would leave it).
        let other = cal.date(byAdding: .day, value: 7, to: Self.monday())!
        let otherKey = store.key(other)
        store.weekCache[otherKey] = (
            CalWeekResponse(ok: true, weekStart: otherKey, days: 7, meetings: []), Date())
        store.schedule(subject: "Next", start: "2026-10-06T10:00:00",
                       end: "2026-10-06T10:30:00", online: true)
        await waitFor("scheduled") { !store.scheduling }
        XCTAssertNil(store.scheduleError)
        XCTAssertTrue(store.meetings.isEmpty, "shown week untouched")
        XCTAssertEqual(store.weekCache[otherKey]?.response.meetings.map(\.id), ["NX"],
                       "actual week's cache upserted")
    }

    /// A re-tap while the create runs is dropped: one runner call, one row.
    func testScheduleInFlightGuardDropsSecondTap() async {
        let box = Box()
        let gate = DispatchSemaphore(value: 0)
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: Self.emptyWeeks(),
            scheduleRunner: { _, _, _, _, _, _ in
                box.calls += 1
                gate.wait()
                return CalEventResult(ok: true, event: Self.row(
                    "C1", start: "2026-09-29T10:00:00", end: "2026-09-29T10:30:00"))
            })
        await store.load()
        store.schedule(subject: "Sync", start: "2026-09-29T10:00:00",
                       end: "2026-09-29T10:30:00", online: true)
        store.schedule(subject: "Sync", start: "2026-09-29T10:00:00",
                       end: "2026-09-29T10:30:00", online: true)
        await waitFor("create started") { box.calls == 1 }
        gate.signal()
        await waitFor("scheduled") { !store.scheduling }
        XCTAssertEqual(box.calls, 1, "second tap dropped")
        XCTAssertEqual(store.meetings.map(\.id), ["C1"])
        XCTAssertNil(store.scheduleError)
    }

    /// Partial success (created, post failed) is explicit; a re-tap
    /// retries only the post with the same submission (no second
    /// create), and the create carried one idempotency key.
    func testSchedulePartialThenRetapRetriesPostOnly() async {
        let box = Box()
        let channel = ChannelTarget(teamID: "T1", channelID: "C1", teamName: "Team", channelName: "General")
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: Self.emptyWeeks(),
            scheduleRunner: { _, _, _, _, _, key in
                box.calls += 1
                box.keys.append(key)
                return CalEventResult(ok: true, event: Self.row(
                    "NEW", start: "2026-09-29T10:00:00", end: "2026-09-29T10:30:00"))
            },
            announceRunner: { _, _, _, _, _, _ in
                if box.failPost { throw CoreCallError.failed("nope") }
            })
        // The created event echoes the submission (Graph echoes subject
        // and wall times), so the re-tap matches the pending post.
        store.schedule(subject: "SNEW", start: "2026-09-29T10:00:00",
                       end: "2026-09-29T10:30:00", online: true, channel: channel)
        await waitFor("partial") { store.pendingPost != nil }
        XCTAssertEqual(box.calls, 1)
        XCTAssertEqual(box.keys.count, 1, "one idempotency key per submission")
        XCTAssertFalse(box.keys[0].isEmpty)
        XCTAssertTrue(store.scheduleError?.contains("channel post") == true)
        // Re-tap: post-only retry, never a second create.
        box.failPost = false
        store.schedule(subject: "SNEW", start: "2026-09-29T10:00:00",
                       end: "2026-09-29T10:30:00", online: true, channel: channel)
        await waitFor("retried") { store.pendingPost == nil && !store.scheduling }
        XCTAssertEqual(box.calls, 1, "retry never re-creates")
        XCTAssertEqual(box.keys.count, 1, "same single key across create and retry")
        XCTAssertEqual(store.meetings.map(\.id), ["NEW"])
        XCTAssertEqual(store.lastAnnouncedChannel, channel)
        XCTAssertNil(store.scheduleError)
    }

    // MARK: - Row 2: cancel + respond

    /// Cancelling a master drops the master and its occurrences from
    /// every collection (week, month, cached weeks, details, series
    /// lists); unrelated rows stay.
    func testCancelMasterRemovesEveryCopy() async {
        let keep = Self.row("Y")
        let master = Self.row("M", info: CalendarEventInfo(kind: .seriesMaster))
        let occ = Self.occurrence("O1", master: "M")
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: Self.emptyWeeks(),
            cancelRunner: { CalCancelResult(ok: true, id: $0) })
        store.meetings = [master, occ, keep]
        store.monthMeetings = [master, occ]
        let k = store.key(Self.monday())
        store.weekCache[k] = (
            CalWeekResponse(ok: true, weekStart: k, days: 7, meetings: [master, occ, keep]), Date())
        store.details["M"] = CalendarEventDetail(event: master)
        store.details["O1"] = CalendarEventDetail(event: occ)
        store.seriesInstances["M"] = [occ]
        store.cancel(eventID: "M")
        await waitFor("cancelled") {
            store.cancelingID == nil && !store.meetings.contains(where: { $0.id == "M" })
        }
        XCTAssertNil(store.cancelError)
        XCTAssertEqual(store.meetings.map(\.id), ["Y"])
        XCTAssertTrue(store.monthMeetings.isEmpty)
        XCTAssertEqual(store.weekCache[k]?.response.meetings.map(\.id), ["Y"])
        XCTAssertTrue(store.details.isEmpty)
        XCTAssertNil(store.seriesInstances["M"], "occurrence list dropped with its master")
    }

    /// Optimistic RSVP covers the signed-in attendee's own row, so the
    /// Tracking groups and "Your response" agree at once.
    func testRespondCoversSignedInAttendeeRow() {
        let me = EventAttendee(name: "Me", email: "me@contoso.example",
                               response: .none, isMe: true)
        let pal = EventAttendee(name: "Pal", email: "pal@contoso.example",
                                response: .accepted)
        let info = CalendarEventInfo(myResponse: .none, attendees: [pal, me])
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: Self.emptyWeeks(), localEdits: true)
        store.meetings = [Self.row("R1", organizer: false, info: info)]
        let row = store.meetings[0]
        store.respond(to: row, .accept)
        let updated = store.meetings[0]
        XCTAssertEqual(updated.info?.myResponse, .accepted)
        XCTAssertEqual(updated.info?.showAs, "busy")
        let mine = updated.info?.attendees.first(where: { $0.isMe })
        XCTAssertEqual(mine?.response, .accepted, "signed-in row follows the RSVP")
        XCTAssertEqual(updated.info?.attendees.first(where: { !$0.isMe })?.response, .accepted,
                       "other rows untouched")
        let accepted = CalendarEventInfo.groups(updated.invitees)
            .first(where: { $0.bucket == .accepted })
        XCTAssertTrue(accepted?.people.contains(where: { $0.isMe }) == true,
                      "Tracking bucket matches Your response")
    }

    /// A failed RSVP rolls back only its own entity's copies: a copy a
    /// concurrent read has since touched keeps the newer value.
    func testRespondFailureRestoresOnlyItsEntity() async {
        let gate = DispatchSemaphore(value: 0)
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: Self.emptyWeeks(),
            runners: CalendarRunners(
                detail: { _ in throw CoreCallError.failed("x") },
                respond: { _, _ in
                    gate.wait()
                    throw CoreCallError.failed("calendar: HTTP 500 (boom)")
                },
                update: { _, _ in throw CoreCallError.failed("x") },
                meetNow: { _ in throw CoreCallError.failed("x") }))
        let prior = Self.row("R1", organizer: false,
                             info: CalendarEventInfo(myResponse: .none, attendees: []))
        store.meetings = [prior]
        store.monthMeetings = [prior]
        store.state = .loaded
        store.respond(to: prior, .accept)
        // A concurrent month re-read lands a newer value before the
        // failure arrives (still on the same mailbox).
        var newer = prior
        newer.info?.myResponse = .declined
        store.monthMeetings = [newer]
        gate.signal()
        await waitFor("rsvp failure") { store.rsvpError != nil }
        XCTAssertEqual(store.meetings[0].info?.myResponse, RSVPResponse.none, "own copy rolled back")
        XCTAssertEqual(store.monthMeetings[0].info?.myResponse, RSVPResponse.declined,
                       "concurrent copy wins over resurrection")
        XCTAssertNotNil(store.rsvpError)
    }

    // MARK: - Row 3: month completeness

    /// A partial month behind a complete one keeps the complete month on
    /// screen and records the failure (weeks + error + retry) instead of
    /// painting missing weeks empty.
    func testShowMonthPartialKeepsLastComplete() async {
        let cal = Self.utcMonday()
        let failKeys = FailBox()
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: cal,
            weekFetcher: { k in
                if failKeys.keys.contains(k) { throw CoreCallError.failed("week down") }
                return CalWeekResponse(ok: true, weekStart: k, days: 7, meetings: [
                    Self.row("W\(k)", start: "2026-09-29T10:00:00", end: "2026-09-29T10:30:00"),
                ])
            })
        store.showMonth(containing: Self.monday())
        await waitFor("september lands") { store.monthLoaded }
        let septRows = store.monthMeetings.map(\.id)
        XCTAssertFalse(septRows.isEmpty)
        let oct = cal.date(from: DateComponents(year: 2026, month: 10, day: 15))!
        let octGrid = store.monthGrid(containing: oct)
        failKeys.keys = [store.key(octGrid.weeks[1])]
        store.showMonth(containing: oct)
        await waitFor("october settles") { !store.isLoadingMonth }
        XCTAssertEqual(store.dayKey(store.monthStart), "2026-09-01", "last complete month kept")
        XCTAssertTrue(store.monthLoaded)
        XCTAssertEqual(store.monthMeetings.map(\.id), septRows, "complete rows kept")
        XCTAssertEqual(store.monthMissingWeeks.count, 1, "missing week explicit, never empty")
        XCTAssertEqual(store.monthError, "Couldn't load this month")
        // RetryMonth re-requests October and lands it whole.
        failKeys.keys = []
        store.retryMonth()
        await waitFor("october lands") { store.dayKey(store.monthStart) == "2026-10-01" }
        XCTAssertTrue(store.monthMissingWeeks.isEmpty)
        XCTAssertNil(store.monthError)
    }

    /// Cached-but-stale weeks always revalidate: a loaded month never
    /// blocks revalidation.
    func testShowMonthRevalidatesStaleWeeks() async {
        let cal = Self.utcMonday()
        let count = Count()
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: cal,
            weekFetcher: { k in
                count.n += 1
                return CalWeekResponse(ok: true, weekStart: k, days: 7, meetings: [])
            })
        store.showMonth(containing: Self.monday())
        await waitFor("month lands") { store.monthLoaded }
        let firstPass = count.n
        XCTAssertGreaterThan(firstPass, 0)
        for (k, v) in store.weekCache {
            store.weekCache[k] = (v.response, Date.distantPast)
        }
        store.showMonth(containing: Self.monday())
        await waitFor("revalidated") { count.n > firstPass && !store.isLoadingMonth }
        XCTAssertTrue(store.monthLoaded)
        XCTAssertNil(store.monthError)
    }

    /// With no complete month on screen, a failed grid is an explicit
    /// partial (error + weeks + retry), never a painted-empty month.
    func testShowMonthPartialWithoutPriorMonthSetsError() async {
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in throw CoreCallError.failed("all weeks down") })
        store.showMonth(containing: Self.monday())
        await waitFor("month settles") { !store.isLoadingMonth }
        XCTAssertFalse(store.monthLoaded, "missing weeks never painted as a month")
        XCTAssertTrue(store.monthMeetings.isEmpty)
        XCTAssertFalse(store.monthMissingWeeks.isEmpty)
        XCTAssertEqual(store.monthError, "Couldn't load this month")
        if case .error(let message) = store.state {
            XCTAssertTrue(message.contains("Couldn't load this month"))
        } else {
            XCTFail("explicit partial surfaces on state, got \(store.state)")
        }
    }
}
