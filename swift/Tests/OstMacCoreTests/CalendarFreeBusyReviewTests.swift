// CalendarFreeBusyReviewTests.swift — review-cal1 C3 regression tests:
// validated suggestion params, midnight-end containment, DST stepping.
// Public API only; synthetic data, zero network.
import XCTest
@testable import OstMacCore

@MainActor
final class CalendarFreeBusyReviewTests: XCTestCase {
    nonisolated static let newYork = TimeZone(identifier: "America/New_York")!

    // MARK: - review-cal1 C3: validated suggestion params

    // Non-positive step used to hang the stepper (the advance was
    // zero/negative, so `while t < from` never terminated); now [].
    // Excluded from the pre-fix sensitivity run: unfixed code hangs
    // here instead of failing, which the hang ceiling would report.
    func testSuggestionNonPositiveStepReturnsEmpty() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let day = cal.date(from: DateComponents(year: 2026, month: 9, day: 29))!
        func at(_ h: Int) -> Date { cal.date(bySettingHour: h, minute: 0, second: 0, of: day)! }
        let people = [CalendarFreeBusy(email: "a", blocks: [])]
        XCTAssertTrue(CalendarFreeBusy.suggestions(people, from: at(8), to: at(18), length: 3600,
                                                   step: 0, calendar: cal).isEmpty)
        XCTAssertTrue(CalendarFreeBusy.suggestions(people, from: at(8), to: at(18), length: 3600,
                                                   step: -15, calendar: cal).isEmpty)
        XCTAssertTrue(CalendarFreeBusy.rankedSuggestions(people, from: at(8), to: at(18), length: 3600,
                                                         step: 0, calendar: cal).isEmpty)
    }

    func testSuggestionParamsInvalidReturnEmpty() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let day = cal.date(from: DateComponents(year: 2026, month: 9, day: 29))!
        func at(_ h: Int) -> Date { cal.date(bySettingHour: h, minute: 0, second: 0, of: day)! }
        let people = [CalendarFreeBusy(email: "a", blocks: [])]
        // Invalid durations never reach DateInterval.
        for bad in [0.0, -60.0, Double.nan, Double.infinity] {
            XCTAssertTrue(CalendarFreeBusy.suggestions(people, from: at(8), to: at(18), length: bad,
                                                       calendar: cal).isEmpty, "length \(bad)")
            XCTAssertTrue(CalendarFreeBusy.rankedSuggestions(people, from: at(8), to: at(18), length: bad,
                                                             calendar: cal).isEmpty, "length \(bad)")
        }
        // Negative limit, backwards and unbounded ranges.
        XCTAssertTrue(CalendarFreeBusy.suggestions(people, from: at(8), to: at(18), length: 3600,
                                                   limit: -1, calendar: cal).isEmpty)
        XCTAssertTrue(CalendarFreeBusy.rankedSuggestions(people, from: at(8), to: at(18), length: 3600,
                                                         limit: -1, calendar: cal).isEmpty)
        XCTAssertTrue(CalendarFreeBusy.suggestions(people, from: at(18), to: at(8), length: 3600,
                                                   calendar: cal).isEmpty)
        XCTAssertTrue(CalendarFreeBusy.suggestions(people, from: at(8),
                                                   to: at(8).addingTimeInterval(400 * 86_400),
                                                   length: 3600, calendar: cal).isEmpty)
    }

    func testMidnightEndSlotIsNotInWorkingHours() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        // Tuesday 23:00 + 1h ends Wednesday 00:00: the old end-minute
        // check (0 <= closing) let it through as "in working hours".
        let tue = cal.date(from: DateComponents(year: 2026, month: 9, day: 29))!
        func at(_ d: Date, _ h: Int) -> Date { cal.date(bySettingHour: h, minute: 0, second: 0, of: d)! }
        let wed = cal.date(byAdding: .day, value: 1, to: tue)!
        let from = at(tue, 23), to = at(wed, 1)
        XCTAssertTrue(CalendarFreeBusy.suggestions([], from: from, to: to, length: 3600, calendar: cal).isEmpty)
        // A slot ending exactly at close still counts: Tuesday 16:00
        // + 1h is suggested, while 16:30 + 1h (ends 17:30) is not.
        let six = CalendarFreeBusy.suggestions([], from: at(tue, 16), to: at(tue, 18), length: 3600,
                                               limit: 3, calendar: cal)
        XCTAssertEqual(six.map(\.start), [at(tue, 16)])
    }

    func testSuggestionsAcrossSpringForward() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = Self.newYork
        // Spring forward Sunday 2026-03-08 (02:00 -> 03:00); range Fri
        // 3/6 08:00 -> Mon 3/9 17:00 local. Stepping is absolute time,
        // containment is instant-based: 34 half-hour 1h slots, all
        // inside 8-17 local, none on the weekend.
        let fri = cal.date(from: DateComponents(year: 2026, month: 3, day: 6))!
        func at(_ d: Date, _ h: Int, _ m: Int = 0) -> Date {
            cal.date(bySettingHour: h, minute: m, second: 0, of: d)!
        }
        let mon = cal.date(byAdding: .day, value: 3, to: fri)!
        let ranked = CalendarFreeBusy.rankedSuggestions([], from: at(fri, 8), to: at(mon, 17),
                                                        length: 3600, step: 30, limit: 60,
                                                        calendar: cal)
        // Friday 8:00–16:30 starts (17) + Monday 8:00–16:30 (17):
        // stepping held absolute time across the Sunday jump and every
        // slot still lands inside 8–17 local.
        XCTAssertEqual(ranked.count, 34)
        for s in ranked {
            let h = cal.component(.hour, from: s.slot.start)
            let e = cal.dateComponents([.hour, .minute], from: s.slot.end)
            XCTAssertGreaterThanOrEqual(h, 8)
            XCTAssertLessThanOrEqual(e.hour! * 60 + e.minute!, 17 * 60)
            XCTAssertTrue(cal.isDate(s.slot.start, inSameDayAs: s.slot.end))
            XCTAssertTrue(s.conflicts.isEmpty)
        }
        XCTAssertEqual(ranked.first?.slot.start, at(fri, 8))
        XCTAssertEqual(ranked.last?.slot.start, at(mon, 16))
        // The transition Sunday is a weekend, so it yields no
        // suggestions even though 8–17 instants exist that day.
        let sun = cal.date(byAdding: .day, value: 2, to: fri)!
        XCTAssertTrue(CalendarFreeBusy.suggestions([], from: at(sun, 0), to: at(sun, 23),
                                                   length: 3600, calendar: cal).isEmpty)
    }
}
