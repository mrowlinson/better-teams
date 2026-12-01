// CalendarRequestIdentityTests.swift — review-cal3 C9: per-operation
// request identity + independent loading state for free/busy, overlay
// (list/week/month) and categories. Zero live network (stub runners).
import XCTest

@testable import OstMacCore

/// Mutable stub behavior across @Sendable test runners.
final class CalStubBox: @unchecked Sendable {
    var failCategories = false
    var monthShouldFail = false
    var slowWeekSeconds: TimeInterval = 0
    var rangeCalls = 0
    let lock = NSLock()
}

@MainActor
final class CalendarRequestIdentityTests: XCTestCase {
    static func store(_ box: CalStubBox) -> CalendarWeekStore {
        CalendarWeekStore(
            weekFetcher: { _ in CalWeekResponse(ok: true, weekStart: 0, days: 7, meetings: []) },
            runners: CalendarRunners(
                detail: { _ in throw CoreCallError.failed("x") },
                respond: { _, _ in },
                update: { _, _ in throw CoreCallError.failed("x") },
                meetNow: { _ in throw CoreCallError.failed("x") },
                schedule: { emails, _, _ in
                    if emails == ["slow@x.example"] { Thread.sleep(forTimeInterval: 0.5) }
                    return emails.map { CalendarFreeBusy(email: $0, blocks: []) }
                },
                categories: {
                    if box.failCategories { throw CoreCallError.failed("categories down") }
                    return [CalendarCategory(name: "c9cat")]
                },
                calendars: { [CalendarFeed(id: "x", name: "X")] },
                calendarRange: { _, from, to in
                    box.lock.lock()
                    box.rangeCalls += 1
                    box.lock.unlock()
                    let span = to.timeIntervalSince(from)
                    if span > 8 * 86_400 {
                        if box.monthShouldFail { throw CoreCallError.failed("month boom") }
                        return []
                    }
                    if box.slowWeekSeconds > 0 { Thread.sleep(forTimeInterval: box.slowWeekSeconds) }
                    return []
                }))
    }

    static func overlaid(_ box: CalStubBox) async -> CalendarWeekStore {
        let store = store(box)
        store.loadCalendars()
        let ok = await TestWait.until { !store.calendarsLoading }
        XCTAssertTrue(ok, "calendars list lands")
        store.overlayIDs.insert("x")
        return store
    }

    // MARK: free/busy

    func testEmptyFreeBusyClearsStaleGrid() async {
        let store = Self.store(CalStubBox())
        let from = Date(), to = from.addingTimeInterval(3600)
        store.loadFreeBusy(["a@x.example"], from: from, to: to)
        let landed = await TestWait.until { !store.freeBusyLoading }
        XCTAssertTrue(landed, "first grid lands")
        XCTAssertFalse(store.freeBusy.isEmpty, "grid seeded")
        store.loadFreeBusy([], from: from, to: to)
        XCTAssertTrue(store.freeBusy.isEmpty, "empty input clears the stale grid")
        XCTAssertFalse(store.freeBusyLoading)
        XCTAssertNil(store.freeBusyError)
    }

    func testStaleFreeBusyCompletionDropped() async {
        let store = Self.store(CalStubBox())
        let from = Date(), to = from.addingTimeInterval(3600)
        store.loadFreeBusy(["slow@x.example"], from: from, to: to)
        store.loadFreeBusy(["fast@x.example"], from: from, to: to)
        let landed = await TestWait.until {
            !store.freeBusyLoading && store.freeBusy.map(\.email) == ["fast@x.example"]
        }
        XCTAssertTrue(landed, "newest free/busy wins")
        try? await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(store.freeBusy.map(\.email), ["fast@x.example"],
                       "slow completion must not publish over the newer grid")
        XCTAssertFalse(store.freeBusyLoading)
    }

    func testAccountSwitchDropsInFlightFreeBusy() async {
        let store = Self.store(CalStubBox())
        let from = Date(), to = from.addingTimeInterval(3600)
        store.accountID = "A"
        store.loadFreeBusy(["slow@x.example"], from: from, to: to)
        store.accountID = "B"
        XCTAssertFalse(store.freeBusyLoading, "switch resets the in-flight indicator")
        try? await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(store.freeBusy.isEmpty, "account A rows never land under B")
        XCTAssertFalse(store.freeBusyLoading)
    }

    // MARK: overlay independence

    func testMonthErrorSurvivesWeekSuccess() async {
        let box = CalStubBox()
        box.monthShouldFail = true
        let store = await Self.overlaid(box)
        store.refreshMonthOverlay()
        let failed = await TestWait.until { store.overlayMonthError != nil }
        XCTAssertTrue(failed, "month failure recorded")
        XCTAssertNotNil(store.overlayError, "union surfaces the month failure")
        store.refreshOverlay()
        let ok = await TestWait.until { !store.overlayWeekLoading }
        XCTAssertTrue(ok, "week fetch lands")
        XCTAssertNil(store.overlayWeekError, "week itself succeeded")
        XCTAssertNotNil(store.overlayError, "week success must not clear the month error")
    }

    func testToggleMidFlightDropsStaleOverlayRows() async {
        let box = CalStubBox()
        box.slowWeekSeconds = 0.4
        let store = await Self.overlaid(box)
        store.refreshOverlay()
        store.setOverlay(id: "x", on: false)
        XCTAssertTrue(store.overlayMeetings.isEmpty, "toggle clears at once")
        try? await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(store.overlayMeetings["x"] == nil,
                      "stale week completion must not restore the toggled-off calendar")
    }

    func testWeekLoadKeepsItsOwnIndicator() async {
        let box = CalStubBox()
        box.slowWeekSeconds = 0.5
        let store = await Self.overlaid(box)
        store.refreshOverlay()
        XCTAssertTrue(store.overlayWeekLoading, "week fetch in flight")
        store.refreshMonthOverlay()
        let monthLanded = await TestWait.until { !store.overlayMonthLoading }
        XCTAssertTrue(monthLanded, "fast month fetch lands")
        XCTAssertTrue(store.overlayWeekLoading, "month completion must not clear week loading")
        XCTAssertTrue(store.overlayLoading, "union stays up while the week fetch runs")
        let weekLanded = await TestWait.until { !store.overlayWeekLoading }
        XCTAssertTrue(weekLanded, "slow week fetch lands")
        XCTAssertFalse(store.overlayLoading, "union clears when every op settles")
    }

    // MARK: categories

    func testCategoriesLoadedOnlyAfterSuccess() async {
        let box = CalStubBox()
        box.failCategories = true
        let store = Self.store(box)
        store.loadCategories()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(store.categoriesLoaded, "failed load must not mark categories loaded")
        box.failCategories = false
        store.loadCategories()
        let ok = await TestWait.until { store.categoriesLoaded }
        XCTAssertTrue(ok, "retry after failure loads and marks loaded")
    }
}
