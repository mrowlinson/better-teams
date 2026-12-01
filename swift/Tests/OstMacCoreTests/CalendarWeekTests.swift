// CalendarWeekTests.swift — B1 calendar lane: week decode, day bucketing,
// store load/schedule/cancel, validation. Fetchers are mocked; no FFI.
import XCTest

@testable import OstMacCore

@MainActor
final class CalendarWeekTests: XCTestCase {
    // MARK: - Fixtures

    nonisolated static func weekJSON() -> CalWeekResponse {
        let json = """
            {"ok":true,"week_start":1790553600,"days":7,"meetings":[\
            {"id":"W1","subject":"Mon standup","start":"2026-09-28T09:00:00.0000000",\
            "end":"2026-09-28T09:15:00.0000000",\
            "join_url":"https://teams.microsoft.com/l/meetup-join/19:abc@thread.v2/0",\
            "organizer":"Doe, Jane","is_online":true},\
            {"id":"W2","subject":"Mon retro","start":"2026-09-28T16:00:00.0000000",\
            "end":"2026-09-28T16:30:00.0000000",\
            "join_url":null,"organizer":null,"is_online":false},\
            {"id":"W3","subject":"Fri demo","start":"2026-10-02T14:00:00.0000000",\
            "end":"2026-10-02T15:00:00.0000000",\
            "join_url":null,"organizer":"Ray, Sam","is_online":false},\
            {"id":"W4","subject":"Unscheduled","start":null,"end":null,\
            "join_url":null,"organizer":null,"is_online":false}]}
            """
        return try! decodeOrThrow(CalWeekResponse.self, from: Data(json.utf8))
    }

    nonisolated static func eventJSON() -> CalEventResult {
        let json = """
            {"ok":true,"event":\
            {"id":"C1","subject":"Sync","start":"2026-09-29T10:00:00",\
            "end":"2026-09-29T10:30:00",\
            "join_url":"https://teams.microsoft.com/l/meetup-join/new",\
            "organizer":null,"is_online":true}}
            """
        return try! decodeOrThrow(CalEventResult.self, from: Data(json.utf8))
    }

    nonisolated static func cancelJSON() -> CalCancelResult {
        let json = #"{"ok":true,"id":"W1"}"#
        return try! decodeOrThrow(CalCancelResult.self, from: Data(json.utf8))
    }

    /// Fixed Monday-first UTC calendar for deterministic bucketing.
    nonisolated static func utcMonday() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.firstWeekday = 2
        return cal
    }

    nonisolated static func monday() -> Date {
        Date(timeIntervalSince1970: 1_790_553_600) // 2026-09-28 Mon 00:00 UTC
    }

    func waitFor(_ what: String, _ cond: @escaping () -> Bool) async throws {
        if await TestWait.until(cond) { return }
        XCTFail("timed out waiting for \(what)")
    }

    // MARK: - Wire decode

    func testDecodeWeek() {
        let response = Self.weekJSON()
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.weekStart, 1_790_553_600)
        XCTAssertEqual(response.days, 7)
        XCTAssertEqual(response.meetings.count, 4)
        XCTAssertEqual(response.meetings[0].id, "W1")
        XCTAssertTrue(response.meetings[0].isJoinable)
        XCTAssertFalse(response.meetings[1].isJoinable)
    }

    func testDecodeEvent() {
        let result = Self.eventJSON()
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.event.id, "C1")
        XCTAssertEqual(result.event.subject, "Sync")
        XCTAssertTrue(result.event.isJoinable)
    }

    func testDecodeCancel() {
        let result = Self.cancelJSON()
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.id, "W1")
    }

    func testErrorEnvelopeThrows() {
        let json = #"{"ok":false,"error":"calweek","detail":"nope"}"#
        XCTAssertThrowsError(
            try decodeOrThrow(CalWeekResponse.self, from: Data(json.utf8)))
    }

    // MARK: - Day bucketing (pure)

    func testDayKeyAndTime() {
        let ms = Self.weekJSON().meetings
        XCTAssertEqual(CalWeek.dayKey(of: ms[0]), "2026-09-28")
        XCTAssertEqual(CalWeek.dayKey(of: ms[2]), "2026-10-02")
        XCTAssertNil(CalWeek.dayKey(of: ms[3]))
        XCTAssertEqual(CalWeek.dayTime(of: ms[0]), "09:00")
        XCTAssertEqual(CalWeek.dayTime(of: ms[1]), "16:00")
        XCTAssertNil(CalWeek.dayTime(of: ms[3]))
    }

    func testBucketColumns() {
        let cols = CalWeek.bucket(
            Self.weekJSON().meetings, weekStart: Self.monday(),
            calendar: Self.utcMonday())
        XCTAssertEqual(cols.count, 7)
        XCTAssertEqual(cols.map(\.count), [2, 0, 0, 0, 1, 0, 0])
        // Monday column sorted by start; unscheduled rows excluded.
        XCTAssertEqual(cols[0].map(\.id), ["W1", "W2"])
        XCTAssertEqual(cols[4].map(\.id), ["W3"])
    }

    func testStartOfWeek() {
        // Wednesday -> Monday midnight.
        let wed = Date(timeIntervalSince1970: 1_790_553_600 + 2 * 86_400 + 3_600)
        XCTAssertEqual(
            CalWeek.startOfWeek(containing: wed, calendar: Self.utcMonday()),
            Self.monday())
    }

    func testGraphDateTime() {
        let d = Date(timeIntervalSince1970: 1_790_553_600 + 10 * 3_600)
        XCTAssertEqual(
            CalWeek.graphDateTime(d, timeZone: TimeZone(identifier: "UTC")!),
            "2026-09-28T10:00:00")
    }

    // MARK: - Store load

    func testLoadHappy() async throws {
        let resp = Self.weekJSON()
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in resp })
        await store.load()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.meetings.count, 4)
        XCTAssertEqual(store.columns.map(\.count), [2, 0, 0, 0, 1, 0, 0])
    }

    func testLoadEmpty() async throws {
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in CalWeekResponse(
                ok: true, weekStart: 1_790_553_600, days: 7, meetings: []) })
        await store.load()
        XCTAssertEqual(store.state, .empty)
        XCTAssertTrue(store.meetings.isEmpty)
    }

    func testLoadError() async throws {
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in throw CoreCallError.failed("nope") })
        await store.load()
        XCTAssertEqual(store.state, .error("nope"))
        XCTAssertTrue(store.meetings.isEmpty)
    }

    func testPrevNextWeekShiftsSevenDays() async throws {
        // The fetcher runs on the multi-threaded BlockingExecutor, so two
        // fetches started back-to-back may call it in either order and from
        // different threads: the log is lock-guarded and only the first
        // (awaited alone) fetch has a pinned position.
        final class SeenBox: @unchecked Sendable {
            private let lock = NSLock()
            private var log: [Int64] = []
            func append(_ v: Int64) { lock.lock(); log.append(v); lock.unlock() }
            var seen: [Int64] { lock.lock(); defer { lock.unlock() }; return log }
        }
        let box = SeenBox()
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: {
                box.append($0)
                return CalWeekResponse(
                    ok: true, weekStart: $0, days: 7, meetings: [])
            })
        store.nextWeek()
        // Wait for the first week to LAND (not just for its fetch to start):
        // while the store is still on its first `.loading` load, paging just
        // moves the target and both loads read the latest week, which is a
        // different (valid) path than the shift-behind-the-shown-week one
        // this test pins.
        try await waitFor("next week lands") {
            box.seen.count == 1 && store.weekStart == Self.monday().addingTimeInterval(7 * 86_400)
                && store.state != .loading
        }
        store.prevWeek()
        store.prevWeek()
        try await waitFor("prev fetches") { box.seen.count == 3 }
        guard box.seen.count == 3 else { return } // waitFor already failed
        try await waitFor("prev week lands") {
            store.weekStart == Self.monday().addingTimeInterval(-7 * 86_400)
        }
        XCTAssertEqual(
            store.weekStart, Self.monday().addingTimeInterval(-7 * 86_400))
        let seen = box.seen
        XCTAssertEqual(seen[0], 1_790_553_600 + 7 * 86_400)
        XCTAssertEqual(
            Set(seen[1...]), [1_790_553_600, 1_790_553_600 - 7 * 86_400])
    }

    /// CALWEEK: an uncached week fetches behind the week on screen —
    /// header (`weekStart`) and rows stay together until it lands.
    func testUncachedWeekKeepsHeaderAndRowsTogetherUntilLanded() async throws {
        let monday = Self.monday()
        let next = Int64(monday.timeIntervalSince1970) + 7 * 86_400
        let release = DispatchSemaphore(value: 0)
        let store = CalendarWeekStore(
            weekStart: monday, calendar: Self.utcMonday(),
            weekFetcher: { start in
                if start == next {
                    release.wait()
                    return CalWeekResponse(ok: true, weekStart: start, days: 7, meetings: [
                        MeetingItem(meetingId: "new-week", subject: "N")])
                }
                return CalWeekResponse(ok: true, weekStart: start, days: 7, meetings: [
                    MeetingItem(meetingId: "old-week", subject: "O")])
            })
        await store.load()
        store.nextWeek()
        try await waitFor("behind fetch starts") { store.isLoadingWeek }
        XCTAssertEqual(store.weekStart, monday)
        XCTAssertEqual(store.meetings.map(\.id), ["old-week"])
        release.signal()
        try await waitFor("new week lands") { store.meetings.map(\.id) == ["new-week"] }
        XCTAssertEqual(store.weekStart, monday.addingTimeInterval(7 * 86_400))
        XCTAssertFalse(store.isLoadingWeek)
    }

    /// CALWEEK: neighbors prefetch; paging to one shows it with no fetch.
    func testPrefetchedWeekShowsWithoutFetch() async throws {
        final class SeenBox: @unchecked Sendable {
            let lock = NSLock(); var seen: [Int64] = []
            func add(_ v: Int64) { lock.lock(); seen.append(v); lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return seen.count }
        }
        let box = SeenBox()
        let monday = Self.monday()
        let store = CalendarWeekStore(
            weekStart: monday, calendar: Self.utcMonday(),
            weekFetcher: { start in
                box.add(start)
                return CalWeekResponse(ok: true, weekStart: start, days: 7, meetings: [
                    MeetingItem(meetingId: "w\(start)", subject: "S")])
            },
            prefetchAdjacentWeeks: true)
        await store.load()
        try await waitFor("neighbors prefetched") { box.count == 3 }
        // Cache writes land when the prefetch entries clear (cache is written in the same step).
        try await waitFor("prefetch cache writes landed") { store.prefetching.isEmpty }
        let prev = Int64(monday.timeIntervalSince1970) - 7 * 86_400
        store.prevWeek()
        XCTAssertEqual(store.weekStart, monday.addingTimeInterval(-7 * 86_400))
        XCTAssertEqual(store.meetings.map(\.id), ["w\(prev)"])
        XCTAssertFalse(store.isLoadingWeek)
    }

    // MARK: - Schedule

    func testScheduleValidationBlocksRunner() async throws {
        final class CountBox: @unchecked Sendable { var calls = 0 }
        let box = CountBox()
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in Self.weekJSON() },
            scheduleRunner: { _, _, _, _, _, _ in
                box.calls += 1
                return Self.eventJSON()
            })
        store.schedule(subject: "   ", start: "2026-09-29T10:00:00",
            end: "2026-09-29T10:30:00", online: true)
        XCTAssertEqual(box.calls, 0)
        XCTAssertNotNil(store.scheduleError)
        store.schedule(subject: "S", start: "2026-09-29T10:30:00",
            end: "2026-09-29T10:00:00", online: false)
        XCTAssertEqual(box.calls, 0)
        XCTAssertNotNil(store.scheduleError)
    }

    func testScheduleHappyAppends() async throws {
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in Self.weekJSON() },
            scheduleRunner: { _, _, _, _, _, _ in Self.eventJSON() })
        await store.load()
        let before = store.meetings.count
        store.showSchedule = true
        store.schedule(subject: "Sync", start: "2026-09-29T10:00:00",
            end: "2026-09-29T10:30:00", online: true)
        try await waitFor("scheduled") { store.meetings.count == before + 1 }
        XCTAssertNil(store.scheduleError)
        XCTAssertFalse(store.showSchedule)
        XCTAssertEqual(store.meetings.last?.id, "C1")
    }

    func testScheduleLocalEdits() async throws {
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in Self.weekJSON() }, localEdits: true)
        await store.load()
        let before = store.meetings.count
        store.schedule(subject: "Local", start: "2026-09-29T10:00:00",
            end: "2026-09-29T10:30:00", online: false)
        XCTAssertEqual(store.meetings.count, before + 1)
        XCTAssertEqual(store.meetings.last?.subject, "Local")
        XCTAssertNil(store.scheduleError)
    }

    func testScheduleErrorSurfaces() async throws {
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in Self.weekJSON() },
            scheduleRunner: { _, _, _, _, _, _ in
                throw CoreCallError.failed("403 forbidden")
            })
        await store.load()
        let before = store.meetings.count
        store.schedule(subject: "Sync", start: "2026-09-29T10:00:00",
            end: "2026-09-29T10:30:00", online: true)
        try await waitFor("schedule error") { store.scheduleError != nil }
        XCTAssertEqual(store.scheduleError, "403 forbidden")
        XCTAssertEqual(store.meetings.count, before)
    }

    // MARK: - Cancel

    func testCancelHappyRemoves() async throws {
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in Self.weekJSON() },
            cancelRunner: { CalCancelResult(ok: true, id: $0) })
        await store.load()
        store.cancel(eventID: "W1")
        try await waitFor("cancelled") {
            !store.meetings.contains(where: { $0.id == "W1" })
        }
        XCTAssertNil(store.cancelError)
        XCTAssertNil(store.cancelingID)
    }

    func testCancelErrorKeepsRow() async throws {
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in Self.weekJSON() },
            cancelRunner: { _ in throw CoreCallError.failed("404 gone") })
        await store.load()
        store.cancel(eventID: "W1")
        try await waitFor("cancel error") { store.cancelError != nil }
        XCTAssertEqual(store.cancelError, "404 gone")
        XCTAssertTrue(store.meetings.contains(where: { $0.id == "W1" }))
        XCTAssertNil(store.cancelingID)
    }

    // MARK: - review-misc4 group 3 (wire keys, in-range dates, unique IDs)

    /// Day keys stay Gregorian when the display calendar is not (a
    /// Buddhist calendar would otherwise shift the year to 2569).
    func testDayKeysUseGregorianForNonGregorianCalendar() {
        var cal = Calendar(identifier: .buddhist)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.firstWeekday = 2
        let keys = CalWeek.dayKeys(weekStart: Self.monday(), calendar: cal)
        XCTAssertEqual(keys.first, "2026-09-28")
        XCTAssertEqual(keys.count, 7)
        XCTAssertEqual(keys.last, "2026-10-04")
    }

    /// Tuesday-start weeks keep only rows inside the asked week
    /// (Monday-anchored offsets spill past the end otherwise).
    func testDemoWeekStaysInRangeForTuesdayStart() throws {
        let gate = try XCTUnwrap(DemoGate.launch(args: ["--demo"]))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.firstWeekday = 3 // Tuesday
        // Tuesday 2026-09-29 00:00 UTC.
        let tuesday = cal.date(from: DateComponents(year: 2026, month: 9, day: 29))!
        let start = Int64(tuesday.timeIntervalSince1970)
        let end = tuesday.addingTimeInterval(7 * 86_400)
        let rows = CalendarDemo.week(gate, start: start, calendar: cal).meetings
        XCTAssertFalse(rows.isEmpty)
        for r in rows {
            let s = try XCTUnwrap(CalendarTime.instant(r.start, zone: "UTC"), "unparseable start: \(r.start ?? "?")")
            XCTAssertTrue(s >= tuesday && s < end, "\(r.id) at \(r.start ?? "?") spills outside the week")
        }
    }

    /// Series instances stay inside [from, to) (whole boundary weeks
    /// page in; only overlapping rows come back).
    func testDemoInstancesStayInRange() throws {
        let gate = try XCTUnwrap(DemoGate.launch(args: ["--demo"]))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.firstWeekday = 2
        let from = cal.date(from: DateComponents(year: 2026, month: 9, day: 28))!
        let to = from.addingTimeInterval(10 * 86_400) // through Oct 7
        let rows = CalendarDemo.instances(
            gate, series: "demo-cal-standup-series", from: from, to: to, calendar: cal)
        XCTAssertFalse(rows.isEmpty)
        for r in rows {
            let s = try XCTUnwrap(CalendarTime.instant(r.start, zone: "UTC"))
            XCTAssertTrue(s >= from && s < to, "\(r.id) at \(r.start ?? "?") spills outside [from, to)")
        }
    }

    /// Budget meetings and weekly overlay occurrences carry unique IDs
    /// (the same static id every week collides across weeks).
    func testDemoBudgetAndOverlayIDsUnique() throws {
        let gate = try XCTUnwrap(DemoGate.launch(args: ["--demo"]))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.firstWeekday = 2
        let thisWeek = CalWeek.startOfWeek(containing: Date(), calendar: cal)
        let lastWeek = cal.date(byAdding: .day, value: -7, to: thisWeek)!
        let curIDs = Set(CalendarDemo.week(
            gate, start: Int64(thisWeek.timeIntervalSince1970), calendar: cal).meetings.map(\.id))
        let lastIDs = Set(CalendarDemo.week(
            gate, start: Int64(lastWeek.timeIntervalSince1970), calendar: cal).meetings.map(\.id))
        XCTAssertTrue(curIDs.isDisjoint(with: lastIDs), "budget ids: \(curIDs.intersection(lastIDs))")
        let o1 = CalendarDemo.overlayMeetings(
            weekStart: Int64(thisWeek.timeIntervalSince1970), calendar: cal).map(\.meetingId)
        let o2 = CalendarDemo.overlayMeetings(
            weekStart: Int64(lastWeek.timeIntervalSince1970), calendar: cal).map(\.meetingId)
        XCTAssertEqual(o1.count, 2)
        XCTAssertTrue(Set(o1).isDisjoint(with: Set(o2)))
        let o1Again = CalendarDemo.overlayMeetings(
            weekStart: Int64(thisWeek.timeIntervalSince1970), calendar: cal).map(\.meetingId)
        XCTAssertEqual(o1, o1Again, "same week, stable ids")
    }

    /// Non-owner free/busy blocks clip to [from, to) (boundary days
    /// otherwise leak blocks outside the asked range).
    func testFreeBusyClippedToRange() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let day = cal.date(from: DateComponents(year: 2026, month: 9, day: 29))!
        let from = day.addingTimeInterval(23 * 3600 + 1800) // 23:30
        let to = day.addingTimeInterval(24 * 3600 + 1800) // next day 00:30
        let busy = CalendarDemo.freeBusy(
            ["someone@example.com"], rows: [], from: from, to: to, calendar: cal)
        XCTAssertFalse(busy.isEmpty)
        for b in busy[0].blocks {
            XCTAssertTrue(b.start >= from && b.end <= to, "block \(b.start)–\(b.end) leaks outside [from, to)")
        }
        // Sanity: a wide range still yields blocks (clipping drops
        // nothing in range).
        let wide = CalendarDemo.freeBusy(
            ["someone@example.com"], rows: [], from: day, to: day.addingTimeInterval(2 * 86_400),
            calendar: cal)
        XCTAssertFalse(wide[0].blocks.isEmpty)
    }
}
