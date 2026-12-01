// MsgS6cRegressionTests.swift — lane msg-s6c: §6 High rows 7-9.
// setPersonal read-back, meeting-options save gating, CalSync planner
// provenance/window/conflict/freshness. Synthetic fixtures only.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS6cRegressionTests: XCTestCase {
    private let upn = "tester@example.com"
    private let now = Date(timeIntervalSince1970: 1_789_000_000)

    private func config(_ mutate: (inout CalSyncConfig) -> Void = { _ in }) -> CalSyncConfig {
        var c = CalSyncConfig(targetUPN: upn)
        mutate(&c)
        return c
    }

    private var utc: TimeZone { TimeZone(identifier: "UTC")! }

    private func wall(_ date: Date) -> String {
        CalendarTime.wallClock(date, in: utc)
    }

    // MARK: - Row 7: update decodes with the me/alias context

    func testUpdateReadBackKeepsIsMe() throws {
        let me = #"{"mail":"ann@contoso.example","userPrincipalName":"ANN@contoso.example"}"#
        let patchReply = """
            {"id":"E1","subject":"Standup","isAllDay":false,
             "start":{"dateTime":"2026-09-29T13:30:00.0000000","timeZone":"UTC"},
             "end":{"dateTime":"2026-09-29T14:15:00.0000000","timeZone":"UTC"},
             "responseStatus":{"response":"accepted"},
             "attendees":[
              {"type":"required","status":{"response":"tentativelyAccepted"},
               "emailAddress":{"name":"Ann Lee","address":"ann@contoso.example"}},
              {"type":"required","status":{"response":"none"},
               "emailAddress":{"name":"Bob Ray","address":"bob@contoso.example"}}]}
            """
        // Request order: the PATCH read-back first, then the /me lookup.
        let http = StubCalendarHTTP([(200, patchReply), (200, me)])
        let tz = TimeZone(identifier: "UTC")!
        var g = CalendarGraph(http: http, token: { "t" }, timeZone: { tz })
        g.lookupSelf = true
        g.profileKey = "msg-s6c-update"
        let row = try g.update(id: "E1", patch: CalendarEventPatch(showAs: "free"))
        let ann = try XCTUnwrap(row.info?.attendees.first { $0.email == "ann@contoso.example" })
        XCTAssertTrue(ann.isMe, "read-back must keep the self mark like list/detail reads")
        XCTAssertEqual(ann.response, .accepted, "read-back must carry the user's own response")
        let bob = try XCTUnwrap(row.info?.attendees.first { $0.email == "bob@contoso.example" })
        XCTAssertFalse(bob.isMe)
        XCTAssertEqual(http.sent.count, 2, "self lookup plus the PATCH")
    }

    // MARK: - Row 7: unapplied read-back is failure, not true-with-error

    func testReminderOffUnappliedIsFailure() async throws {
        let base = try CalendarEvents.single(Data(CalendarDetailTests.invite.utf8)).row
        let on = CalendarEventPatch(reminderMinutes: 15).applied(to: base)
        let detail = CalendarEventDetail(event: on, bodyHTML: nil, bodyText: nil, attachments: [], recurrence: nil)
        let store = CalendarWeekStore(
            weekFetcher: { _ in CalWeekResponse(ok: true, weekStart: 0, days: 7, meetings: [on]) },
            runners: CalendarRunners(
                detail: { _ in detail }, respond: { _, _ in },
                update: { _, _ in on },
                meetNow: { _ in throw CoreCallError.failed("x") },
                remove: { _ in throw CoreCallError.failed("x") }))
        await store.load()
        let ok = await store.setPersonal(on, CalendarEventPatch(reminderMinutes: -1))
        XCTAssertFalse(ok, "a read-back proving the change did not stick is a failure")
        XCTAssertEqual(store.personalError, "Outlook kept the reminder on for this event")
        XCTAssertNotNil(store.row(id: "E9")?.info?.reminderMinutes, "shows the truth, not the request")
    }

    // MARK: - Row 8: unknown option values are recorded, not conflated

    func testSelectionRecordsUnrecognizedValues() throws {
        let rows = [
            MeetingOptionRow(name: "AutoAdmittedUsersOption", type: "List", currentValue: "FutureValue"),
            MeetingOptionRow(name: "WhoCanPresentOption", type: "List", currentValue: "Everyone"),
        ]
        let sel = try MeetingOptionsReader.selection(status: 200, rows: rows)
        XCTAssertNil(sel.lobby, "unparsable lobby value resolves to nothing")
        XCTAssertEqual(sel.presenters, .everyone)
        XCTAssertEqual(sel.unrecognized, ["AutoAdmittedUsersOption"])
        // Fully supported input records nothing.
        let clean = try MeetingOptionsReader.selection(
            status: 200,
            rows: [MeetingOptionRow(name: "AutoAdmittedUsersOption", type: "List", currentValue: "Everyone")])
        XCTAssertTrue(clean.unrecognized.isEmpty)
        XCTAssertEqual(clean.lobby, .everyone)
    }

    // MARK: - Row 8: "Specific people" is refused at the write boundary

    func testSaveOptionsRejectsNewSpecificPeople() async {
        final class CallBox: @unchecked Sendable { var calls = 0 }
        let box = CallBox()
        let row = MeetingItem(meetingId: "ev-1", subject: "Standup", isOrganizer: true)
        let store = CalendarWeekStore(
            weekFetcher: { _ in CalWeekResponse(ok: true, weekStart: 0, days: 7, meetings: [row]) },
            runners: CalendarRunners(
                detail: { _ in throw CoreCallError.failed("x") }, respond: { _, _ in },
                update: { id, _ in throw CoreCallError.failed("x") },
                meetNow: { _ in throw CoreCallError.failed("x") },
                remove: { _ in throw CoreCallError.failed("x") },
                setMeetingOptions: { _, _, _ in
                    box.calls += 1
                    return MeetingOptionsReader.Selection(lobby: .everyone, presenters: .everyone)
                }))
        let refused = await store.saveOptions(row, lobby: .everyone, presenters: .specific)
        XCTAssertNil(refused, "a new Specific-people choice must not be posted")
        XCTAssertNotNil(store.optionsError)
        XCTAssertEqual(box.calls, 0, "refused write never reaches the runner")
        // Echoing the server's own current value is a no-op, not a new choice.
        store.optionsSelections[row.id] = MeetingOptionsReader.Selection(lobby: .everyone, presenters: .specific)
        let echoed = await store.saveOptions(row, lobby: .invited, presenters: .specific)
        XCTAssertNotNil(echoed)
        XCTAssertEqual(box.calls, 1)
    }

    // MARK: - Row 9: unknown tombstones are held even with propagation on

    func testUnknownTombstoneHeldWithFlagOn() throws {
        let c = config { $0.deletionPropagationEnabled = true }
        let plan = try CalSyncPlanner.planInbound(
            delta: CalDeltaPage(events: [GraphDeltaEvent(id: "g-gone", deleted: true)]),
            knownGraphIDs: ["g1"], config: c, accountUPN: upn, now: now)
        XCTAssertFalse(plan.ekOps.contains { $0.isDelete }, "unknown ids never plan deletes")
        XCTAssertEqual(plan.heldDeletes.count, 1)
        XCTAssertEqual(plan.heldDeletes[0].graphID, "g-gone")
        XCTAssertTrue(plan.heldDeletes[0].reason.contains("mirror mapping"))
        XCTAssertTrue(plan.log.contains { $0.kind == "delete-held" })
    }

    // MARK: - Row 9: dated tombstones prove window membership first

    func testDatedTombstoneOutOfWindowDropped() throws {
        let c = config { $0.deletionPropagationEnabled = true }
        let plan = try CalSyncPlanner.planInbound(
            delta: CalDeltaPage(events: [GraphDeltaEvent(
                id: "g-old",
                start: wall(now.addingTimeInterval(60 * 86_400)),
                end: wall(now.addingTimeInterval(60 * 86_400 + 3_600)),
                deleted: true)]),
            knownGraphIDs: ["g-old"], config: c, accountUPN: upn, now: now)
        XCTAssertTrue(plan.ekOps.isEmpty, "provably out-of-window tombstone plans nothing")
        XCTAssertTrue(plan.heldDeletes.isEmpty, "provably out-of-window tombstone holds nothing")
        XCTAssertTrue(plan.log.contains { $0.kind == "out-of-window" })
    }

    // MARK: - Row 9: single-bound events prove membership by the known instant

    func testSingleBoundWindowEdges() throws {
        let page = CalDeltaPage(events: [
            GraphDeltaEvent(id: "started-long-ago", start: wall(now.addingTimeInterval(-60 * 86_400))),
            GraphDeltaEvent(id: "starts-inside", start: wall(now.addingTimeInterval(86_400))),
            GraphDeltaEvent(id: "ends-way-late", end: wall(now.addingTimeInterval(60 * 86_400))),
            GraphDeltaEvent(id: "ends-inside", end: wall(now.addingTimeInterval(86_400))),
        ])
        let plan = try CalSyncPlanner.planInbound(
            delta: page, knownGraphIDs: [], config: config(),
            accountUPN: upn, now: now)
        XCTAssertTrue(plan.ekOps.contains { $0.graphID == "starts-inside" })
        XCTAssertTrue(plan.ekOps.contains { $0.graphID == "ends-inside" })
        XCTAssertFalse(plan.ekOps.contains { $0.graphID == "started-long-ago" })
        XCTAssertFalse(plan.ekOps.contains { $0.graphID == "ends-way-late" })
        XCTAssertEqual(plan.log.filter { $0.kind == "out-of-window" }.count, 2)
        // Same rule outbound.
        let out = try CalSyncPlanner.planOutbound(
            changes: [
                EKEventChange(localID: "l-in", start: wall(now.addingTimeInterval(86_400))),
                EKEventChange(localID: "l-out", start: wall(now.addingTimeInterval(-60 * 86_400))),
            ],
            config: config(), accountUPN: upn, now: now)
        XCTAssertTrue(out.graphOps.contains {
            if case .create("l-in", _, _, _) = $0 { return true }
            return false
        })
        XCTAssertFalse(out.graphOps.contains {
            if case .create("l-out", _, _, _) = $0 { return true }
            return false
        })
    }

    // MARK: - Row 9: conflicts derive from applicable ops only

    func testConflictOnlyFromApplicableOps() throws {
        let plan = try CalSyncPlanner.planBidirectional(
            delta: CalDeltaPage(events: [GraphDeltaEvent(
                id: "g1", subject: "Far future",
                start: wall(now.addingTimeInterval(60 * 86_400)),
                end: wall(now.addingTimeInterval(60 * 86_400 + 3_600)))]),
            knownGraphIDs: ["g1"],
            localChanges: [EKEventChange(localID: "l1", graphID: "g1", subject: "Local")],
            config: config(), accountUPN: upn, now: now)
        XCTAssertTrue(plan.conflictsTeamsWon.isEmpty, "a dropped inbound op conflicts with nothing")
        XCTAssertTrue(plan.log.contains { $0.kind == "out-of-window" })
        XCTAssertTrue(plan.graphOps.contains {
            if case .update("g1", _, _, _) = $0 { return true }
            return false
        }, "the local change survives when nothing applicable touched it")
    }

    // MARK: - Row 9: plans go stale at execution

    func testExecuteRefusesStalePlan() throws {
        var c = config()
        c.dryRun = false; c.liveWritesEnabled = true
        let plan = try CalSyncPlanner.planInbound(
            delta: CalDeltaPage(events: [GraphDeltaEvent(
                id: "g1", subject: "Near",
                start: wall(now.addingTimeInterval(86_400)),
                end: wall(now.addingTimeInterval(90_000)))]),
            knownGraphIDs: [], config: c, accountUPN: upn, now: now)
        XCTAssertFalse(plan.ekOps.isEmpty)
        let ek = MockEKSink(boundAccountUPN: upn)
        let gr = MockGraphSink(boundAccountUPN: upn)
        XCTAssertThrowsError(try CalSyncExecutor.execute(
            plan: plan, config: c, ekSink: ek, graphSink: gr,
            now: now.addingTimeInterval(31 * 86_400))) { err in
            XCTAssertEqual(err as? CalSyncError, .stalePlan)
        }
        XCTAssertEqual(ek.calls.count, 0)
        XCTAssertEqual(gr.calls.count, 0)
        // The same plan executes fine while fresh.
        let receipt = try CalSyncExecutor.execute(
            plan: plan, config: c, ekSink: ek, graphSink: gr, now: now)
        XCTAssertFalse(receipt.dryRun)
        XCTAssertEqual(ek.calls.count, 1)
    }
}
