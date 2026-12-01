// MsgB06RegressionTests.swift — lane msg-b06: meeting controls bound to
// the exact connected call + meeting (B11), and calendar/activity/
// approvals caches invalidated at account switches (B12). Stub
// transports only; zero live network.
import Foundation
import XCTest

@testable import OstMacCore

/// A thread-safe gate: the stub transport signals `entered`, then blocks
/// until the test releases it — so the switch lands mid-flight.
final class MsgB06Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var _entered = false
    private let sema = DispatchSemaphore(value: 0)

    func enter() {
        lock.lock(); _entered = true; lock.unlock()
    }

    var entered: Bool {
        lock.lock(); defer { lock.unlock() }; return _entered
    }

    func waitForEntry() async -> Bool {
        await TestWait.until { self.entered }
    }

    /// Block the transport until `release()` (10s ceiling: never hang
    /// the suite; the caller treats a timeout as a thrown error).
    func park() throws {
        if sema.wait(timeout: .now() + 10) == .timedOut {
            throw CoreCallError.failed("msg-b06 test gate timed out")
        }
    }

    func release() { sema.signal() }
}

@MainActor
final class MsgB06RegressionTests: XCTestCase {
    nonisolated static func utcMonday() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.firstWeekday = 2
        return cal
    }

    nonisolated static func monday() -> Date {
        Date(timeIntervalSince1970: 1_790_553_600) // 2026-09-28 Mon 00:00 UTC
    }

    nonisolated static func weekResponse(_ meetings: [MeetingItem]) -> CalWeekResponse {
        CalWeekResponse(ok: true, weekStart: 1_790_553_600, days: 7, meetings: meetings)
    }

    nonisolated static func runners(
        detail: @escaping @Sendable (String) throws -> CalendarEventDetail =
            { _ in throw CoreCallError.failed("no detail") }
    ) -> CalendarRunners {
        CalendarRunners(
            detail: detail,
            respond: { _, _ in },
            update: { _, _ in throw CoreCallError.failed("no update") },
            meetNow: { _ in throw CoreCallError.failed("no meetnow") })
    }

    nonisolated static func meeting(
        _ id: String, thread: String = "19:meeting_abc@thread.v2"
    ) -> MeetingItem {
        MeetingItem(
            meetingId: id, subject: "Standup",
            joinURL: "https://teams.microsoft.com/l/meetup-join/\(thread)/0",
            isOnline: true)
    }

    nonisolated static func connectedCall(id: String, thread: String) -> CallInfo {
        CallInfo(
            id: id, dir: "out", peer: "p", thread: thread, state: "connected",
            connectedAt: 1_790_553_600)
    }

    // MARK: - B11: capture legs bind to the exact call

    func testCaptureRefusalNeedsConnectedCall() {
        XCTAssertEqual(
            CallStore.captureRefusal(call: nil, expectedID: nil),
            "Recording needs a connected call")
        let ringing = CallInfo(
            id: "c1", dir: "in", peer: "p", thread: "19:meeting_abc@thread.v2",
            state: "ringing")
        XCTAssertEqual(
            CallStore.captureRefusal(call: ringing, expectedID: nil),
            "Recording needs a connected call")
    }

    func testCaptureRefusalBindsExactCallID() {
        let live = Self.connectedCall(id: "cA", thread: "19:meeting_abc@thread.v2")
        XCTAssertNil(CallStore.captureRefusal(call: live, expectedID: nil))
        XCTAssertNil(CallStore.captureRefusal(call: live, expectedID: "cA"))
        XCTAssertEqual(
            CallStore.captureRefusal(call: live, expectedID: "cB"),
            "That call already ended — rejoin to control recording")
    }

    func testSetRecordingRefusesUnexpectedCallID() {
        // Live store, no call: the dispatch recheck refuses before any
        // FFI (never touches the core).
        let store = CallStore()
        store.setRecording(true, forCallID: "ghost")
        XCTAssertFalse(store.recording)
        XCTAssertNotNil(store.controlsError)
    }

    func testOnlineMeetingIDMappedFromWire() throws {
        let json = """
            {"id":"E1","subject":"Standup","isAllDay":false,
             "start":{"dateTime":"2026-09-29T13:30:00.0000000","timeZone":"UTC"},
             "end":{"dateTime":"2026-09-29T13:45:00.0000000","timeZone":"UTC"},
             "isOnlineMeeting":true,
             "onlineMeeting":{"id":"MSpk_live_abc","joinUrl":"https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0"}}
            """
        let (row, _) = try CalendarEvents.single(Data(json.utf8))
        XCTAssertEqual(row.id, "E1", "event id stays the row identity")
        XCTAssertEqual(row.onlineMeetingID, "MSpk_live_abc")
        XCTAssertNotEqual(row.onlineMeetingID, row.id)
    }

    func testOnlineMeetingIDNilWithoutServiceID() throws {
        let json = """
            {"id":"E9","subject":"Plain","isAllDay":false,
             "start":{"dateTime":"2026-09-29T13:30:00.0000000","timeZone":"UTC"},
             "end":{"dateTime":"2026-09-29T13:45:00.0000000","timeZone":"UTC"},
             "isOnlineMeeting":true,
             "onlineMeeting":{"joinUrl":"https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0"}}
            """
        let (row, _) = try CalendarEvents.single(Data(json.utf8))
        XCTAssertNil(row.onlineMeetingID, "no service id: server blocks stay hidden")
        XCTAssertEqual(row.chatThreadID, "19:meeting_abc@thread.v2")
    }

    // MARK: - B12: week fetch dropped after a switch

    func testWeekFetchDroppedAfterAccountSwitch() async throws {
        let gate = MsgB06Gate()
        let aMeetings = [Self.meeting("A1")]
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in
                gate.enter()
                try gate.park()
                return Self.weekResponse(aMeetings)
            })
        store.accountID = "A"
        let flight = Task { await store.load() }
        let _ok0 = await gate.waitForEntry()
        XCTAssertTrue(_ok0, "fetch started")
        store.accountID = "B"
        gate.release()
        await flight.value
        XCTAssertTrue(store.meetings.isEmpty, "A's rows never land under B")
        XCTAssertEqual(store.state, .loading)
    }

    func testPrefetchDroppedAfterAccountSwitch() async throws {
        let gate = MsgB06Gate()
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in
                gate.enter()
                try gate.park()
                return Self.weekResponse([Self.meeting("A1")])
            })
        store.accountID = "A"
        let flight = Task { await store.prefetchWeek(offset: 0) }
        let _ok0 = await gate.waitForEntry()
        XCTAssertTrue(_ok0, "prefetch started")
        store.accountID = "B"
        gate.release()
        await flight.value
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(store.meetings.isEmpty, "A's prefetch never paints B")
    }

    func testShowMonthDroppedAfterAccountSwitch() async throws {
        let gate = MsgB06Gate()
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in
                gate.enter()
                try gate.park()
                return Self.weekResponse([Self.meeting("A1")])
            })
        store.accountID = "A"
        store.showMonth(containing: Self.monday())
        let _ok0 = await gate.waitForEntry()
        XCTAssertTrue(_ok0, "month fetch started")
        store.accountID = "B"
        // Fan-out read: release every parked week fetch (one signal per
        // grid week), or the group never returns and the stale write
        // lands after the assertions.
        for _ in 0 ..< 8 { gate.release() }
        // Fire-and-forget pipeline: yield until its stale continuation
        // has run (it returns before any cache/disk publish).
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertFalse(store.monthLoaded, "A's month never marks B loaded")
        XCTAssertTrue(store.monthMeetings.isEmpty, "A's rows never land under B")
    }

    func testAccountTransitionClearsAccountData() async throws {
        let aMeetings = [Self.meeting("A1")]
        let store = CalendarWeekStore(
            weekStart: Self.monday(), calendar: Self.utcMonday(),
            weekFetcher: { _ in Self.weekResponse(aMeetings) },
            runners: Self.runners(detail: { id in
                CalendarEventDetail(event: Self.meeting(id))
            }))
        store.accountID = "A"
        await store.load()
        XCTAssertEqual(store.meetings.count, 1, "A week lands")
        store.loadDetail(id: "A1")
        let detailLanded = await TestWait.until({ store.details["A1"] != nil })
        XCTAssertTrue(detailLanded, "A detail lands")
        store.loadCategories()
        store.accountID = "B"
        XCTAssertTrue(store.meetings.isEmpty, "week rows cleared")
        XCTAssertEqual(store.state, .loading)
        XCTAssertTrue(store.details.isEmpty, "details cleared")
        XCTAssertTrue(store.monthMeetings.isEmpty, "month rows cleared")
        XCTAssertFalse(store.monthLoaded)
    }

    // MARK: - B12: activity feed dropped after a switch

    func testActivityRefreshDroppedAfterAccountSwitch() async throws {
        final class FeedBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _calls = 0
            let gate = MsgB06Gate()

            func read() throws -> [ActivityItem] {
                lock.lock(); _calls += 1; let n = _calls; lock.unlock()
                if n == 1 {
                    gate.enter()
                    try gate.park()
                    return [ActivityItem(
                        kind: .mention, chatID: "cA", messageID: "mA",
                        actor: "Ava", chatName: "A chat", snippet: "hi A",
                        at: 1_790_553_600)]
                }
                return [ActivityItem(
                    kind: .mention, chatID: "cB", messageID: "mB",
                    actor: "Bo", chatName: "B chat", snippet: "hi B",
                    at: 1_790_553_700)]
            }
        }
        let box = FeedBox()
        let defaults = MemoryDefaults()
        let store = ActivityStore(
            defaults: defaults, key: ActivityStore.key(for: "A"))
        store.feedReader = { try box.read() }
        let first = Task { await store.refresh() }
        let _ok0 = await box.gate.waitForEntry()
        XCTAssertTrue(_ok0, "feed read started")
        store.resetForAccount(key: ActivityStore.key(for: "B"))
        let second = Task { await store.refresh() }
        await second.value
        box.gate.release()
        await first.value
        XCTAssertEqual(
            store.items.map(\.id), ["mention:cB:mB"],
            "only B's rows survive; A's stale read drops")
        let persisted = ActivityStore(
            defaults: defaults, key: ActivityStore.key(for: "B"))
        XCTAssertEqual(persisted.items.map(\.id), ["mention:cB:mB"])
        let aPersisted = ActivityStore(
            defaults: defaults, key: ActivityStore.key(for: "A"))
        XCTAssertTrue(aPersisted.items.isEmpty, "A's dropped read never persists")
    }

    func testActivityResetClearsLastError() async throws {
        let store = ActivityStore(
            defaults: MemoryDefaults(), key: ActivityStore.key(for: "A"))
        store.feedReader = { throw CoreCallError.failed("feed down") }
        await store.refresh()
        XCTAssertNotNil(store.lastError, "failure recorded")
        store.resetForAccount(key: ActivityStore.key(for: "B"))
        XCTAssertNil(store.lastError, "old account's error never explains B")
    }

    // MARK: - B12: approvals reset drops the old session

    func testApprovalResetDropsInFlightLoad() async throws {
        let gate = MsgB06Gate()
        let itemJSON = """
            {"id":"a1","displayName":"Travel","approvalType":"basic",\
            "state":"pending","createdDateTime":"2026-11-10T14:00:00Z"}
            """
        let store = ApprovalStore(
            listFetcher: {
                gate.enter()
                try gate.park()
                return Data("{\"value\":[\(itemJSON)]}".utf8)
            },
            responsesFetcher: { _ in Data("{\"value\":[]}".utf8) })
        let flight = Task { await store.load() }
        let _ok0 = await gate.waitForEntry()
        XCTAssertTrue(_ok0, "approvals load started")
        store.resetForAccount()
        gate.release()
        await flight.value
        XCTAssertTrue(store.items.isEmpty, "A's rows never publish after reset")
        XCTAssertEqual(store.state, .loading)
    }
}
