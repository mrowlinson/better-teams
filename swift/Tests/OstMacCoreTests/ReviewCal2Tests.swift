// ReviewCal2Tests.swift — review-cal2 lane: regression tests for
// OstMac_Code_Review §4 C5-C8. Stub transport / synthetic data only;
// zero live network.
import Foundation
import XCTest

@testable import OstMacCore

final class ReviewCal2Tests: XCTestCase {
    nonisolated static let utc = TimeZone(identifier: "UTC")!
    nonisolated static let newYork = TimeZone(identifier: "America/New_York")!
    nonisolated static let enUS = Locale(identifier: "en_US")

    // MARK: - C5 EventBodyRender

    func testHrefMatchesRealAttribute() {
        XCTAssertEqual(
            EventBodyRender.href("a data-href=\"https://evil.example/x\" href=\"https://good.example/y\""),
            URL(string: "https://good.example/y"),
            "data-href must not match")
        XCTAssertEqual(EventBodyRender.href("a href=https://good.example/y"),
                       URL(string: "https://good.example/y"), "unquoted value runs to whitespace")
        XCTAssertEqual(EventBodyRender.href("a  HREF  =  \"https://good.example/y\"  "),
                       URL(string: "https://good.example/y"), "whitespace around =")
        XCTAssertNil(EventBodyRender.href("a href=\"javascript:evil()\""), "unsafe scheme stays dropped")
        XCTAssertNil(EventBodyRender.href("a data-href=\"https://good.example/y\""), "attribute-less anchor")
        XCTAssertNil(EventBodyRender.href("a"))
    }

    func testZUnicodeTextBeforeLinkParses() {
        // U+0130 lowercases to two chars, so a whole-string lowercase
        // changes indices: tokenize the original instead.
        let html = "<p>İ state</p><a href=\"https://contoso.example/notes\">notes</a>"
        let out = EventBodyRender.attributed(html: html)
        XCTAssertTrue(String(out.characters).contains("notes"))
        XCTAssertEqual(out.runs.compactMap(\.link), [URL(string: "https://contoso.example/notes")!])
    }

    // MARK: - C6 duplicate / strip / all-day

    func testDuplicateEscapesPlainTextBody() {
        let timed = MeetingItem(meetingId: "E", subject: "S",
                                start: "2026-09-28T09:30:00", end: "2026-09-28T09:45:00")
        let detail = CalendarEventDetail(event: timed, bodyHTML: nil,
                                         bodyText: "a <b> & \"q\"\nline2",
                                         attachments: [], recurrence: nil)
        let html = CalendarEventDraft.duplicate(of: timed, detail: detail).bodyHTML ?? ""
        XCTAssertTrue(html.contains("&lt;b&gt;"), html)
        XCTAssertTrue(html.contains("&amp;"), html)
        XCTAssertFalse(html.contains("<b>"), "raw markup must not reach bodyHTML: \(html)")
    }

    func testStripKeepsProseMentions() {
        let prose = "We discussed the Microsoft Teams meeting, notes attached."
        XCTAssertEqual(CalendarEventDraft.stripTeamsBlock(prose), prose, "prose is not a join block")
        XCTAssertEqual(
            CalendarEventDraft.stripTeamsBlock("<p>Sync</p><hr><h2>Microsoft Teams meeting</h2><p>Join</p>"),
            "<p>Sync</p>", "structural block cut at the rule, never mid-tag")
    }

    func testDuplicateAllDayIsFloating() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = Self.newYork
        let row = MeetingItem(meetingId: "A", subject: "Offsite",
                              start: "2026-09-05", end: "2026-09-06", isAllDay: true)
        let draft = CalendarEventDraft.duplicate(of: row, detail: nil, calendar: cal)
        XCTAssertEqual(String(CalendarTime.wallClock(draft.start, in: cal.timeZone).prefix(10)), "2026-09-05")
        XCTAssertEqual(String(CalendarTime.wallClock(draft.end, in: cal.timeZone).prefix(10)), "2026-09-06")
        let sent = draft.body(in: cal.timeZone)
        let startDT = (sent["start"] as? [String: String])?["dateTime"]
        XCTAssertEqual(startDT, CalendarTime.wallClock(draft.start, in: cal.timeZone),
                       "live body matches the demo zone, not UTC")
        XCTAssertTrue(startDT?.hasSuffix("T00:00:00") ?? false, "floating midnight: \(startDT ?? "?")")
    }

    // MARK: - C7 patch / instants / display

    func testAppliedInitializesNilInfo() {
        let legacy = MeetingItem(meetingId: "L", subject: "Legacy")
        XCTAssertNil(legacy.info)
        let patched = CalendarEventPatch(location: "Room 1", showAs: "free").applied(to: legacy)
        XCTAssertEqual(patched.info?.showAs, "free", "nil info must not swallow the patch")
        XCTAssertEqual(patched.info?.location, "Room 1")
        XCTAssertNil(CalendarEventPatch(subject: "x").applied(to: legacy).info,
                     "untouched fields leave info alone")
    }

    func testAppliedRefreshesUTCInstants() {
        let row = MeetingItem(meetingId: "E1", subject: "S",
                              start: "2026-09-29T09:30:00", end: "2026-09-29T10:00:00",
                              utcStart: "2026-09-29T13:30:00", utcEnd: "2026-09-29T14:00:00")
        let patched = CalendarEventPatch(start: "2026-09-29T11:00:00", end: "2026-09-29T11:30:00",
                                         timeZone: "America/New_York").applied(to: row)
        XCTAssertEqual(patched.utcStart, "2026-09-29T15:00:00", "11:00 EDT = 15:00 UTC")
        XCTAssertEqual(patched.utcEnd, "2026-09-29T15:30:00")
        XCTAssertEqual(CalendarTime.localize(patched, to: Self.newYork).start, "2026-09-29T11:00:00",
                       "no stale-instant revert on relocalize")
    }

    func testInstantHonorsOffsetsAcrossDST() {
        // Summer (EDT, after the Mar 8 transition) and winter (EST).
        XCTAssertEqual(CalendarTime.instant("2026-03-09T08:00:00-04:00", zone: "UTC"),
                       CalendarTime.instant("2026-03-09T12:00:00", zone: "UTC"))
        XCTAssertEqual(CalendarTime.instant("2026-01-09T08:00:00-05:00", zone: "UTC"),
                       CalendarTime.instant("2026-01-09T13:00:00", zone: "UTC"))
        XCTAssertNil(CalendarTime.instant("2026-09-29T14:00:00", zone: "No Such Zone"),
                     "unknown zones are nil, never silent UTC")
    }

    // MARK: - C8 identity / recurrence / addresses / webinar

    func testAliasMarksMeAndSubstitutesResponse() throws {
        let json = """
            {"id":"E9","subject":"Sync",
             "start":{"dateTime":"2026-09-29T13:30:00.0000000","timeZone":"UTC"},
             "end":{"dateTime":"2026-09-29T14:00:00.0000000","timeZone":"UTC"},
             "responseStatus":{"response":"accepted"},
             "attendees":[{"type":"required","status":{"response":"none"},
               "emailAddress":{"name":"Alias","address":"alias@contoso.example"}}]}
            """
        let row = try CalendarEvents.single(Data(json.utf8), tz: Self.utc,
                                            me: "primary@contoso.example",
                                            meAliases: ["alias@contoso.example"]).row
        let attendee = try XCTUnwrap(row.info?.attendees.first)
        XCTAssertTrue(attendee.isMe)
        XCTAssertEqual(attendee.response, .accepted, "alias entry carries the user's own response")
    }

    func testYearlyRecurrenceHonorsInterval() throws {
        func recurrence(_ s: String) throws -> GraphEventWire.Recurrence {
            try JSONDecoder().decode(GraphEventWire.Recurrence.self, from: Data(s.utf8))
        }
        // Month names come from ambient `monthSymbols` (M06-style on
        // this host), so pin the interval wording structurally.
        let abs = try recurrence(
            #"{"pattern":{"type":"absoluteYearly","interval":2,"dayOfMonth":15,"month":6},"range":{"type":"noEnd","startDate":"2026-06-15"}}"#)
        let absSummary = CalendarEvents.recurrenceSummary(abs)
        XCTAssertTrue(absSummary.hasPrefix("Occurs every 2 years on "), absSummary)
        XCTAssertTrue(absSummary.contains(" 15 starting Jun 15, 2026"), absSummary)
        let rel = try recurrence(
            #"{"pattern":{"type":"relativeYearly","interval":3,"daysOfWeek":["tuesday"],"index":"first","month":9},"range":{"type":"noEnd","startDate":"2026-09-01"}}"#)
        let relSummary = CalendarEvents.recurrenceSummary(rel)
        XCTAssertTrue(relSummary.hasPrefix("Occurs every 3 years on the first Tuesday of "), relSummary)
        XCTAssertTrue(relSummary.contains("starting Sep 1, 2026"), relSummary)
        let single = try recurrence(
            #"{"pattern":{"type":"absoluteYearly","month":6,"dayOfMonth":15},"range":{"type":"noEnd","startDate":"2026-06-15"}}"#)
        let singleSummary = CalendarEvents.recurrenceSummary(single)
        XCTAssertTrue(singleSummary.hasPrefix("Occurs every "), singleSummary)
        XCTAssertFalse(singleSummary.contains("years"), singleSummary)
    }

    func testAddressRulesRejectDoubleAtAndWhitespace() {
        for bad in ["a@@b.co", "a@b c.co", "a@b\tc.co", "a @b.co"] {
            XCTAssertFalse(ShareOutlookDraft.isValidAddress(bad), bad)
            XCTAssertFalse(CalendarWeekStore.looksLikeAddress(bad), bad)
        }
        XCTAssertTrue(ShareOutlookDraft.isValidAddress("x@y.zz"))
        XCTAssertTrue(CalendarWeekStore.looksLikeAddress("x@y.zz"))
    }

    func testSendRejectsInvalidDraftBeforeTransport() {
        let stub = OOOStubHTTP()
        XCTAssertThrowsError(try ShareOutlookGraph(http: stub) { "token" }.send(
            ShareOutlookDraft(to: "a@@b.co", subject: "S", body: "B")))
        XCTAssertTrue(stub.calls.isEmpty, "invalid draft never reaches the wire")
    }

    func testDisplayStartReadsWallTimeBothSidesOfDST() throws {
        var nyc = Calendar(identifier: .gregorian)
        nyc.timeZone = Self.newYork
        let wall = DateFormatter()
        wall.locale = Locale(identifier: "en_US_POSIX")
        wall.calendar = Calendar(identifier: .gregorian)
        wall.timeZone = Self.newYork
        wall.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let winterDate = try XCTUnwrap(wall.date(from: "2026-01-15T09:30:00"))
        let summerDate = try XCTUnwrap(wall.date(from: "2026-07-15T09:30:00"))
        let winterNoon = nyc.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: 12))!
        let summerNoon = nyc.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 12))!
        // The shared clock formats (narrow spaces and all); the parse —
        // wall in-zone, not UTC — is what this pins.
        XCTAssertEqual(MeetingItem.shortWallTime("2026-01-15T09:30:00", now: winterNoon,
                                                 timeZone: Self.newYork, locale: Self.enUS),
                       TeamsTime.clock(winterDate, timeZone: Self.newYork, locale: Self.enUS))
        XCTAssertEqual(MeetingItem.shortWallTime("2026-07-15T09:30:00", now: summerNoon,
                                                 timeZone: Self.newYork, locale: Self.enUS),
                       TeamsTime.clock(summerDate, timeZone: Self.newYork, locale: Self.enUS))
        XCTAssertNotEqual(ChatMessage.shortTime("2026-01-15T09:30:00", now: winterNoon,
                                                timeZone: Self.newYork, locale: Self.enUS), "9:30 AM",
                          "UTC parse shifts the wall clock")
        let row = MeetingItem(meetingId: "E", subject: "S", start: "2026-01-15T09:30:00")
        XCTAssertEqual(row.displayStart, MeetingItem.shortWallTime("2026-01-15T09:30:00"))
    }

    func testWebinarPatchEncodesItemBody() {
        let p = WebinarPatch(title: "Q4 Review", description: "Quarterly review")
        XCTAssertEqual(p.body["displayName"] as? String, "Q4 Review")
        let desc = p.body["description"] as? [String: String]
        XCTAssertEqual(desc?["content"], "Quarterly review")
        XCTAssertEqual(desc?["contentType"], "text")
        XCTAssertNil(p.body["audience"], "audience is create-time only")
        XCTAssertTrue(WebinarPatch(title: nil, description: nil).isEmpty)
    }
}
