// ReviewCal4Tests.swift — lane review-cal4 regression tests (C13–C16).
// Synthetic data only, no network. Each test fails on the unfixed code
// (behavior tests at runtime, new-API tests by absence) and passes fixed.
import Foundation
import XCTest
@testable import OstMacCore

@MainActor
final class ReviewCal4Tests: XCTestCase {
    /// Wait up to `ceiling` seconds for `cond`; fail the test otherwise.
    func settle(_ msg: String, ceiling: Double = 5, _ cond: @escaping () -> Bool) async {
        let ok = await TestWait.until(ceiling: ceiling) { cond() }
        XCTAssertTrue(ok, "timed out waiting for \(msg)")
    }

    // MARK: - C13 planner demo

    /// Demo fixtures with one richly-attributed task.
    static func richTasksJSON() -> PlannerTasksResponse {
        let json = """
            {"ok":true,"plan_id":"P1","tasks":[\
            {"id":"T9","plan_id":"P1","bucket_id":"B1","title":"Rich",\
            "percent":50,"completed":false,"priority":1,\
            "due":"2030-05-04T12:00:00.0000000","etag":"W/\\"e9\\"",\
            "assignees":["u1"],"labels":[1],"thread":"thread-9"}]}
            """
        return try! decodeOrThrow(PlannerTasksResponse.self, from: Data(json.utf8))
    }

    static func demoModel(tasks: PlannerTasksResponse? = nil) -> PlannerViewModel {
        PlannerViewModel(
            teamsFetcher: { PlannerTests.teamsJSON() },
            plansFetcher: { _ in PlannerTests.plansJSON() },
            bucketsFetcher: { _ in PlannerTests.bucketsJSON() },
            tasksFetcher: { _ in tasks ?? PlannerTests.tasksJSON() },
            localEdits: true)
    }

    /// C13: demo complete/reopen must preserve assignees, labels and
    /// thread ID (the old copy helper rebuilt the row without them).
    func testDemoSetPreservesTaskFields() async {
        let model = Self.demoModel(tasks: Self.richTasksJSON())
        await model.load()
        XCTAssertEqual(model.tasks.count, 1)
        model.complete(taskID: "T9")
        XCTAssertTrue(model.tasks[0].completed)
        XCTAssertEqual(model.tasks[0].assignees, ["u1"])
        XCTAssertEqual(model.tasks[0].labels, [1])
        XCTAssertEqual(model.tasks[0].threadID, "thread-9")
        model.reopen(taskID: "T9")
        XCTAssertFalse(model.tasks[0].completed)
        XCTAssertEqual(model.tasks[0].assignees, ["u1"])
        XCTAssertEqual(model.tasks[0].labels, [1])
        XCTAssertEqual(model.tasks[0].threadID, "thread-9")
    }

    /// C13: demo ids are UUIDs — delete-then-add never reuses one, and
    /// two created plans never collide (count-based ids did both).
    func testDemoIDsUniqueAcrossDeleteAdd() async {
        let model = Self.demoModel()
        await model.load()
        let before = model.tasks.count
        model.add(bucketID: "B1", title: "Fresh")
        XCTAssertEqual(model.tasks.count, before + 1)
        let first = model.tasks.last!.taskId
        model.deleteTask(taskID: first)
        XCTAssertEqual(model.tasks.count, before)
        model.add(bucketID: "B1", title: "Fresh again")
        XCTAssertEqual(model.tasks.count, before + 1)
        XCTAssertNotEqual(model.tasks.last!.taskId, first)
        model.createPlan(teamID: "G1", title: "Board A")
        model.createPlan(teamID: "G1", title: "Board B")
        let ids = model.plans.suffix(2).map(\.planId)
        XCTAssertNotEqual(ids[0], ids[1])
        XCTAssertTrue(ids.allSatisfy { $0.hasPrefix("demo-plan-local-") })
    }

    /// C13: a board/plans reload re-reads the static fixtures — the demo
    /// ledger must re-apply local edits instead of erasing them.
    func testDemoLedgerSurvivesBoardReload() async {
        let taskCalls = LockedBox(0)
        let model = PlannerViewModel(
            teamsFetcher: { PlannerTests.teamsJSON() },
            plansFetcher: { _ in PlannerTests.plansJSON() },
            bucketsFetcher: { _ in PlannerTests.bucketsJSON() },
            tasksFetcher: { _ in
                taskCalls.mutate { $0 += 1 }
                return PlannerTests.tasksJSON()
            },
            localEdits: true)
        await model.load()
        XCTAssertEqual(model.tasks.map(\.taskId), ["T1", "T2"])
        model.complete(taskID: "T1")
        model.add(bucketID: "B1", title: "Fresh")
        let freshID = model.tasks.last!.taskId
        model.deleteTask(taskID: "T2")
        model.refresh()
        await settle("board reload") { taskCalls.value >= 2 }
        await settle("ledger applied") {
            model.tasks.contains { $0.taskId == "T1" && $0.completed }
                && model.tasks.contains { $0.taskId == freshID }
                && !model.tasks.contains { $0.taskId == "T2" }
        }
        XCTAssertFalse(model.tasks.contains { $0.taskId == "T2" })
    }

    /// C13: plan-list fetches run in bounded-parallel batches — all teams
    /// still load, but never more than `planFetchConcurrency` at once.
    func testLoadAllPlansCapsConcurrency() async {
        let teams = (0 ..< 10).map { "{\"id\":\"G\($0)\",\"name\":\"T\($0)\",\"channels\":[]}" }
            .joined(separator: ",")
        let teamsResp = try! decodeOrThrow(
            TeamsResponse.self, from: Data("{\"ok\":true,\"teams\":[\(teams)]}".utf8))
        let probe = LockedBox((cur: 0, max: 0))
        let fetched = LockedBox([String]())
        let model = PlannerViewModel(
            teamsFetcher: { teamsResp },
            plansFetcher: { id in
                probe.mutate { p in p.cur += 1; p.max = max(p.max, p.cur) }
                Thread.sleep(forTimeInterval: 0.2)
                probe.mutate { $0.cur -= 1 }
                fetched.mutate { $0.append(id) }
                return PlannerPlansResponse(ok: true, group_id: id, plans: [])
            },
            bucketsFetcher: { _ in PlannerTests.bucketsJSON() },
            tasksFetcher: { _ in PlannerTests.tasksJSON() })
        await model.load()
        XCTAssertEqual(Set(fetched.value).count, 10)
        XCTAssertLessThanOrEqual(probe.value.max, PlannerViewModel.planFetchConcurrency)
    }

    /// C13: a completed task due long before this week sits in
    /// "Completed", not "This week"; far-past incomplete work is overdue.
    func testScheduleGroupsOldCompleted() {
        var cal = Calendar(identifier: .gregorian)
        cal.firstWeekday = 2
        let now = cal.date(from: DateComponents(year: 2026, month: 10, day: 6, hour: 12))!
        func dated(_ id: String, _ iso: String?, completed: Bool = false) -> PlannerTask {
            PlannerTask(taskId: id, planId: "P1", bucketId: "B1", title: id,
                        percent: completed ? 100 : 0, completed: completed, due: iso)
        }
        let tasks = [
            dated("ancient-done", "2020-05-01T12:00:00Z", completed: true),
            dated("ancient-open", "2020-05-01T12:00:00Z"),
            dated("done-today", "2026-10-06T12:00:00Z", completed: true),
            dated("none", nil),
        ]
        let groups = PlannerViewModel.scheduleGroups(tasks, now: now, calendar: cal)
        XCTAssertEqual(groups.map(\.title),
                       ["Overdue", "Today", "Completed", "No due date"])
        XCTAssertEqual(groups[0].tasks.map(\.taskId), ["ancient-open"])
        XCTAssertEqual(groups[1].tasks.map(\.taskId), ["done-today"])
        XCTAssertEqual(groups[2].tasks.map(\.taskId), ["ancient-done"])
        XCTAssertEqual(groups[3].tasks.map(\.taskId), ["none"])
    }

    // MARK: - C14 read sync

    /// Records writes; fails the first `bookmarkFailures` bookmark PUTs.
    final class BookmarkFlakyWriter: @unchecked Sendable {
        private let lock = NSLock()
        private var _puts: [(chat: String, name: String)] = []
        private var _remaining: Int
        init(bookmarkFailures: Int) { _remaining = bookmarkFailures }
        var puts: [(chat: String, name: String)] {
            lock.withLock { _puts }
        }
        var writer: ReadSync.Writer {
            { [self] chat, name, _, _ in
                lock.withLock { _puts.append((chat, name)) }
                let fail = lock.withLock { () -> Bool in
                    guard name == "consumptionHorizonBookmark", _remaining > 0 else { return false }
                    _remaining -= 1
                    return true
                }
                if fail { throw CoreCallError.failed("read_state: bookmark HTTP 500") }
            }
        }
    }

    func calMsg(_ id: String) -> ChatMessage {
        ChatMessage(id: id, sender: "Emma Clark", timestamp: "", content: "hi")
    }

    /// C14: a horizon PUT that lands followed by a bookmark failure must
    /// keep the desired write — the retry resends horizon + bookmark and
    /// only then clears the bookmark.
    func testBookmarkFailureKeepsDesiredWrite() async {
        let chat = "19:a_b@unq.gbl.spaces"
        let open = ReadViewGate(isOpen: true, windowActive: true, atLatest: true, loaded: true)
        let w = BookmarkFlakyWriter(bookmarkFailures: 1)
        let s = ReadSync(writer: w.writer, now: { 1_760_000_000_999 })
        s.retryDelayNs = 0
        s.adopt(horizons: [chat: "1760000000100;1760000000500;0"],
                markedUnread: [chat], listed: [chat])
        await s.viewed(chatID: chat, messages: [calMsg("1760000000100")], gate: open)?.value
        await settle("bookmark retry") { w.puts.count >= 4 }
        XCTAssertEqual(w.puts.map(\.name),
                       ["consumptionhorizon", "consumptionHorizonBookmark",
                        "consumptionhorizon", "consumptionHorizonBookmark"])
        XCTAssertFalse(s.bookmarked.contains(chat))
    }

    /// C14: `reset()` drops chains, queued views, holds and cached state.
    /// A first write starts (its PUT is unavoidable once started); a
    /// second write queued behind it must never reach the transport
    /// after the reset, and no stale state is adopted.
    func testResetDropsSessionState() async {
        let chat = "19:a_b@unq.gbl.spaces"
        let open = ReadViewGate(isOpen: true, windowActive: true, atLatest: true, loaded: true)
        let gate = LockedBox(false)
        let puts = LockedBox(0)
        let s = ReadSync(writer: { _, _, _, _ in
            let n = puts.mutate { (n: inout Int) -> Int in n += 1; return n }
            if n == 1 { while !gate.value { Thread.sleep(forTimeInterval: 0.01) } }
        }, now: { 1_760_000_000_999 })
        s.adopt(horizons: [:], markedUnread: [chat], listed: [chat])
        let t1 = s.viewed(chatID: chat, messages: [calMsg("1760000000100")], gate: open)
        XCTAssertNotNil(t1)
        await settle("first write started") { puts.value >= 1 }
        let t2 = s.viewed(chatID: chat, messages: [calMsg("1760000000200")], gate: open)
        XCTAssertNotNil(t2)
        s.reset()
        gate.value = true
        await t1?.value
        await t2?.value
        await settle("chain drains") { s.activeChains == 0 }
        XCTAssertEqual(puts.value, 1, "queued link never reaches the transport after reset")
        XCTAssertTrue(s.readThrough.isEmpty)
        XCTAssertTrue(s.bookmarked.isEmpty)
    }

    /// C14: an older tail after a newer send never fires, and a stale
    /// peer frontier never moves a newer one back.
    func testReceiptPositionsAreMonotonic() {
        let r = ReceiptStore(sender: { _, _ in
            XCTFail("older tail must not send")
        }, fetcher: { _ in [] })
        r.noteSent(chatID: "t", messageID: "10")
        XCTAssertFalse(r.shouldSend(chatID: "t", latestID: "5"))
        r.sendReadPosition(chatID: "t", latestID: "5")
        XCTAssertEqual(r.sent["t"], "10")
        r.adopt(threadID: "t", peers: ["u": "10"])
        r.apply(threadID: "t", receipts: [ReadReceipt(user: "u", message_id: "5")])
        XCTAssertEqual(r.map["t"]?["u"], "10")
        XCTAssertTrue(ReceiptStore.isNewerPosition("11", than: "10"))
        XCTAssertFalse(ReceiptStore.isNewerPosition("10", than: "10"))
    }

    // MARK: - C15 unread

    /// C15: snapshot/restore round-trips one chat's badge state without
    /// touching other chats.
    func testUnreadSnapshotRestore() {
        let u = UnreadStore(dock: FakeDockBadge())
        u.ingest(decision: .notify(reason: "direct"), chatID: "a", openChatID: nil)
        u.markUnread(chatID: "a")
        u.ingest(decision: .notify(reason: "direct"), chatID: "b", openChatID: nil)
        let prior = u.snapshot(chatID: "a")
        u.markRead(chatID: "a")
        XCTAssertFalse(u.isUnread(chatID: "a"))
        XCTAssertTrue(u.isUnread(chatID: "b"))
        u.restore(prior, chatID: "a")
        XCTAssertTrue(u.isUnread(chatID: "a"))
        XCTAssertTrue(u.isUnread(chatID: "b"))
        XCTAssertTrue(u.isOverridden(chatID: "a"))
    }

    /// C15: one server-read seed clears BOTH the horizon override and a
    /// live-accrued count in a single pass (the old code consulted the
    /// stale override set for the second clear and kept the count).
    func testSeedClearsOverrideAndLiveCountTogether() {
        let u = UnreadStore(dock: FakeDockBadge())
        let at = Date(timeIntervalSince1970: 1_760_000_000.2)
        u.ingest(decision: .notify(reason: "direct"), chatID: "c",
                 openChatID: nil, messageAt: at)
        XCTAssertTrue(u.isUnread(chatID: "c"))
        u.markUnread(chatID: "c")
        let fetch = Date().addingTimeInterval(1)
        u.seed([UnreadSeed(chatID: "c", unread: false, lastMessageAt: at)],
               asOf: fetch)
        XCTAssertFalse(u.isUnread(chatID: "c"), "read seed clears override + live count")
    }

    // MARK: - C16 notes

    static func gatedFetchers(appendCalls: LockedBox<Int>,
                              pageCalls: LockedBox<Int>,
                              pageGate: LockedBox<Bool>,
                              pageFailures: LockedBox<Int> = LockedBox(0)) -> NotesStore.Fetchers {
        // Decoded once on the caller (the fetch closures run off-main).
        let nbs = NotesTests.notebooksJSON()
        let secs = NotesTests.sectionsJSON()
        let pg = NotesTests.pageJSON()
        return NotesStore.Fetchers(
            notebooks: { _ in nbs },
            sections: { _, _ in secs },
            page: { _, _ in
                pageCalls.mutate { $0 += 1 }
                while !pageGate.value { Thread.sleep(forTimeInterval: 0.01) }
                let fail = pageFailures.mutate { (n: inout Int) -> Bool in
                    guard n > 0 else { return false }
                    n -= 1
                    return true
                }
                if fail { throw CoreCallError.failed("page HTTP 500") }
                return pg
            },
            append: { id, _, _ in
                appendCalls.mutate { $0 += 1 }
                return NoteAppendResponse(ok: true, id: id)
            })
    }

    /// C16: a later selection change must not strand `appending == true`.
    /// The stale append completion drops; the scope change clears the
    /// claim at once.
    func testAppendSurvivesLaterSelectionChange() async {
        let appends = LockedBox(0), pages = LockedBox(0)
        let gate = LockedBox(false)
        let store = NotesStore(fetchers: Self.gatedFetchers(
            appendCalls: appends, pageCalls: pages, pageGate: gate))
        store.open(groupID: nil)
        await settle("notebooks") { store.state == .loaded }
        store.selectNotebook("nb-1")
        await settle("sections") { !store.sections.isEmpty }
        store.selectPage("p-1")
        store.append(text: "hello")
        XCTAssertTrue(store.appending)
        store.selectNotebook("nb-2") // scope moves while append in flight
        gate.value = true
        await settle("append settles") { !store.appending }
        // The stale write never issues: the scope moved before the Task
        // could start (no suspension between append and selectNotebook
        // on this actor), so the token check drops it. The flag was
        // already cleared by the scope change itself.
        XCTAssertEqual(appends.value, 0)
        XCTAssertNil(store.appendError)
    }

    /// C16: selecting an empty section invalidates the previous
    /// section's in-flight page load — no stale page publishes.
    func testEmptySectionLeavesNoStalePage() async {
        let appends = LockedBox(0), pages = LockedBox(0)
        let gate = LockedBox(false)
        let store = NotesStore(fetchers: Self.gatedFetchers(
            appendCalls: appends, pageCalls: pages, pageGate: gate))
        store.open(groupID: nil)
        await settle("notebooks") { store.state == .loaded }
        store.selectNotebook("nb-1")
        await settle("sections") { !store.sections.isEmpty }
        // s-1 holds pages: its first page starts loading, then the owner
        // picks the empty section before the load lands.
        store.selectSection("s-1")
        store.selectSection("s-2") // empty: no new load, old one invalid
        gate.value = true
        await settle("load settles") { pages.value >= 1 }
        // Let the stale completion run, then assert nothing published.
        let ok = await TestWait.until(ceiling: 2) { store.page != nil }
        XCTAssertFalse(ok, "stale page load must not publish")
        XCTAssertNil(store.selectedPageID)
        XCTAssertNil(store.page)
    }

    /// C16: after the write lands, a failed readback retries the read —
    /// the write itself runs exactly once (no duplicate paragraph).
    func testAppendReadbackFailureRetriesReadNotWrite() async {
        let appends = LockedBox(0), pages = LockedBox(0)
        let failures = LockedBox(0)
        let store = NotesStore(fetchers: Self.gatedFetchers(
            appendCalls: appends, pageCalls: pages,
            pageGate: LockedBox(true), pageFailures: failures))
        store.open(groupID: nil)
        await settle("notebooks") { store.state == .loaded }
        store.selectNotebook("nb-1")
        await settle("sections") { !store.sections.isEmpty }
        store.selectPage("p-1")
        await settle("page") { store.page != nil }
        failures.value = 1 // next page read (the append readback) fails
        store.append(text: "hello")
        await settle("append lands") { !store.appending }
        XCTAssertEqual(appends.value, 1, "write runs exactly once")
        XCTAssertEqual(pages.value, 3, "initial load + failed readback + retry")
        XCTAssertNil(store.appendError)
        XCTAssertNotNil(store.page)
    }
}
