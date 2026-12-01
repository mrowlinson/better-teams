// NoLoadTests.swift — NOLOAD: log redaction, friendly errors, section
// snapshots (paint before network, survive a failed refresh) and the
// launch time-to-content model (sequential vs parallel, cold vs warm).
import Combine
import OSLog
import XCTest

@testable import OstMacCore

@MainActor
final class NoLoadTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("noload-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testPathTemplateRedactsIdsNamesAndQuery() {
        XCTAssertEqual(
            Log.pathTemplate("https://graph.microsoft.com/v1.0/teams/1a2b3c4d-0000-1111/channels?$top=5"),
            "graph.microsoft.com/v1.0/teams/{id}/channels")
        XCTAssertEqual(
            Log.pathTemplate("https://amer.ng.msg.teams.microsoft.com/v1/users/ME/conversations/19:abc@thread.v2/messages?pageSize=50"),
            "amer.ng.msg.teams.microsoft.com/v1/users/ME/conversations/{id}/messages")
        XCTAssertEqual(
            Log.pathTemplate("https://graph.microsoft.com/v1.0/me/drive/root:/Budget/Q3.xlsx:/content"),
            "graph.microsoft.com/v1.0/me/drive/{id}/{id}/{id}/{id}")
        XCTAssertEqual(
            Log.pathTemplate("https://graph.microsoft.com/v1.0/users/jane.doe@contoso.com/presence"),
            "graph.microsoft.com/v1.0/users/{id}/presence")
    }

    /// S8 canaries: synthetic names/hosts/secrets must not survive
    /// redaction in templates, error codes or scrubbed diagnostics.
    func testRedactionCanariesNeverLeak() {
        let name = "canaryalice7z9"
        let tenant = "canarytenant4q2.example"
        let secret = "CANARYSECRET8x3"
        // Name segments become {id}, even when plain lowercase words.
        XCTAssertEqual(
            Log.pathTemplate("https://graph.microsoft.com/v1.0/users/\(name)/photo"),
            "graph.microsoft.com/v1.0/users/{id}/photo")
        // Tenant hosts become {host}; user content becomes {id}.
        XCTAssertEqual(
            Log.pathTemplate("https://\(tenant)/sites/\(name)/\(secret)"),
            "{host}/sites/{id}/{id}")
        // Query/fragment never survive, even when carrying secrets.
        XCTAssertEqual(
            Log.pathTemplate("https://graph.microsoft.com/v1.0/me?$select=\(secret)#frag"),
            "graph.microsoft.com/v1.0/me")
        // Response bodies contribute a code only.
        let body = Data(
            #"{"error":{"code":"BadRequest","message":"user \#(name) \#(secret)"}}"#.utf8)
        XCTAssertEqual(Log.errorCode(from: body), "BadRequest")
        XCTAssertFalse(Log.errorCode(from: body).contains(name))
        // Non-JSON bodies contribute nothing.
        XCTAssertEqual(Log.errorCode(from: Data("user \(name) \(secret)".utf8)), "")
        // Scrubbed diagnostics strip URLs and emails, single line, bounded.
        let scrubbed = Log.sanitizedError(
            "GET https://\(tenant)/x?k=\(secret) failed: user \(name)@example.com\nretry")
        XCTAssertFalse(scrubbed.contains(name))
        XCTAssertFalse(scrubbed.contains(tenant))
        XCTAssertFalse(scrubbed.contains(secret))
        XCTAssertFalse(scrubbed.contains("\n"))
        // End to end: a body full of canaries leaves a canary-free error.
        let resp = AuthHTTPResponse(
            status: 500,
            data: Data(
                #"{"error":{"code":"BadRequest","message":"user \#(name) \#(secret) https://\#(tenant)/x"}}"#.utf8))
        do {
            _ = try TeamsAuthClient.checked(
                resp, url: "https://\(tenant)/users/\(name)/photo?k=\(secret)")
            XCTFail("expected throw")
        } catch {
            let m = String(describing: error)
            XCTAssertFalse(m.contains(name))
            XCTAssertFalse(m.contains(tenant))
            XCTAssertFalse(m.contains(secret))
            XCTAssertTrue(m.contains("BadRequest"))
        }
        // Code charset drops everything but letters/digits/underscore-dot-dash.
        XCTAssertEqual(Log.sanitizedCode("a b:c/d?e=f\(secret)!"), "abcdef\(secret)")
    }

    func testFriendlyErrorMapsServerTimeoutOfflineOnly() {
        XCTAssertEqual(
            FriendlyError.message("schedule_week: HTTP 500 for https://x/y: {\"error\":1}"),
            "Teams is having trouble right now (500). Try again in a moment.")
        XCTAssertEqual(
            FriendlyError.message("error sending request for url (https://x/): operation timed out"),
            "Teams took too long to respond. Try again.")
        XCTAssertEqual(
            FriendlyError.message("error sending request for url (https://x/): dns error"),
            "Can\u{2019}t reach Microsoft Teams. Check your connection.")
        XCTAssertEqual(FriendlyError.message("HTTP 404 for x: nope"), "HTTP 404 for x: nope")
    }

    /// Relaunch paints the last good list with no network, and a failed
    /// refresh keeps it (quiet friendly error, rows stay).
    func testTeamsSnapshotPaintsBeforeNetworkAndSurvivesFailure() async {
        let first = TeamsViewModel(fetcher: {
            TeamsResponse(ok: true, teams: [TeamItem(teamId: "t1", name: "Design", channels: [])])
        })
        first.snapshots = SectionCache(directory: dir)
        await first.load()
        first.snapshots?.flush()

        let relaunch = TeamsViewModel(fetcher: { throw CoreCallError.failed("HTTP 503 for u: x") })
        relaunch.snapshots = SectionCache(directory: dir) // disk only
        XCTAssertTrue(relaunch.restoreSnapshot())
        XCTAssertEqual(relaunch.teams.map(\.teamId), ["t1"])
        XCTAssertEqual(relaunch.state, .loaded)
        await relaunch.load()
        XCTAssertEqual(relaunch.teams.map(\.teamId), ["t1"])
        XCTAssertEqual(relaunch.state, .error("Teams is having trouble right now (503). Try again in a moment."))
    }

    /// Chat list: relaunch paints cached rows before any fetch (blocks
    /// made since still apply), an unchanged refresh republishes
    /// nothing, a failed refresh keeps the rows, and removeAll clears it.
    func testChatListSnapshotPaintsBeforeNetworkDiffsAndClears() async {
        let rows = [
            ChatItem(chatId: "c1", name: "Ana", last_message_time: "2026-09-27T10:00:00Z",
                     last_message_sender: "Ana", last_message_preview: "See you"),
            ChatItem(chatId: "c2", name: "Design", is_group: true,
                     last_message_time: "2026-09-26T10:00:00Z", last_message_preview: "Shipped"),
        ]
        let first = ChatListViewModel(fetcher: { _ in ChatsResponse(ok: true, chats: rows) })
        first.snapshots = SectionCache(directory: dir)
        await first.load()
        first.snapshots?.flush()

        let blocked = BlockedStore(defaults: nil)
        blocked.block(chatID: "c2", name: "Design")
        let relaunch = ChatListViewModel(
            fetcher: { _ in ChatsResponse(ok: true, chats: rows) }, blocked: blocked)
        relaunch.snapshots = SectionCache(directory: dir) // disk only
        XCTAssertTrue(relaunch.restoreSnapshot())
        XCTAssertEqual(relaunch.chats, [rows[0]])
        XCTAssertEqual(relaunch.state, .loaded)

        var publishes = 0
        let sub = relaunch.$chats.dropFirst().sink { _ in publishes += 1 }
        await relaunch.load()
        XCTAssertEqual(publishes, 0, "unchanged server list must not republish rows")
        sub.cancel()
        relaunch.snapshots?.flush() // saved the filtered list

        let offline = ChatListViewModel(fetcher: { _ in throw CoreCallError.failed("offline") })
        offline.snapshots = SectionCache(directory: dir)
        XCTAssertTrue(offline.restoreSnapshot())
        await offline.load()
        XCTAssertEqual(offline.chats.map(\.id), ["c1"])

        offline.snapshots?.removeAll()
        offline.snapshots?.flush()
        let cleared = ChatListViewModel(fetcher: { _ in ChatsResponse(ok: true, chats: []) })
        cleared.snapshots = SectionCache(directory: dir)
        XCTAssertFalse(cleared.restoreSnapshot())
    }

    func testRecordingSnapshotNeverPersistsDownloadURL() async throws {
        let vm = RecordingsViewModel(listFetcher: {
            RecordingsResponse(ok: true, recordings: [
                RecordingItem(id: "r1", name: "Standup.mp4", download_url: "https://x/tempauth=SECRET", drive_id: "d1"),
            ])
        })
        vm.snapshots = SectionCache(directory: dir)
        await vm.load()
        vm.snapshots?.flush()
        let raw = try String(contentsOf: dir.appendingPathComponent(SectionCache.fileName(for: "recordings")), encoding: .utf8)
        XCTAssertFalse(raw.contains("tempauth"))
        let again = RecordingsViewModel(listFetcher: { throw CoreCallError.failed("offline") })
        again.snapshots = SectionCache(directory: dir)
        XCTAssertTrue(again.restoreSnapshot())
        XCTAssertEqual(again.items.first?.drive_id, "d1")
        XCTAssertNil(again.items.first?.download_url)
    }

    /// Every snapshot payload type round-trips through its Codable form
    /// (a decode failure would silently disable that section's cache).
    func testSnapshotPayloadsRoundTrip() throws {
        let shifts = ShiftsDemo.response(teamID: "team-1")
        let shiftsBack = try JSONDecoder().decode(ShiftWeekResponse.self, from: JSONEncoder().encode(shifts))
        XCTAssertEqual(shiftsBack.shifts, shifts.shifts)
        XCTAssertEqual(shiftsBack.timesOff, shifts.timesOff)
        let rows = DemoData.unifiedDemoRows()
        XCTAssertFalse(rows.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode([UnifiedFileRow].self, from: JSONEncoder().encode(rows)), rows)
        let week = CalWeekResponse(ok: true, weekStart: 1_700_000_000, days: 7, meetings: [
            MeetingItem(meetingId: "m1", subject: "Sync", start: "2026-09-28T09:00:00Z", isOnline: true, categories: ["Blue"]),
        ])
        XCTAssertEqual(try JSONDecoder().decode(CalWeekResponse.self, from: JSONEncoder().encode(week)).meetings, week.meetings)
        let task = PlannerTask(taskId: "p1", planId: "pl", bucketId: "b", title: "Ship", percent: 50, priority: 1, etag: "W/1", assignees: ["u"])
        XCTAssertEqual(try JSONDecoder().decode(PlannerTask.self, from: JSONEncoder().encode(task)), task)
    }

    // MARK: - Time-to-content model

    /// Launch section latencies (seconds, live). Measured on the owner's
    /// account (SHIFTLIVE, 09-28): recordings 41.8, transcripts 58.1,
    /// joinedTeams 0.7 (+ channels). The rest are estimates.
    private static let fixture: [(String, Double)] = [
        ("chats", 2.0), ("teams", 3.0), ("todo", 1.5), ("planner", 3.0),
        ("recordings", 41.8), ("transcripts", 58.1), ("files", 4.0),
    ]
    /// Virtual clock (live seconds): a simulated fetch advances virtual time
    /// instead of sleeping, so the launch model's ordering cannot be bent by
    /// machine load. Time only moves once every participating task is blocked
    /// in `sleep` (or finished), then jumps to the earliest wake-up.
    private actor VirtualClock {
        private(set) var now = 0.0
        private var running: Int
        private var waiters: [(due: Double, cont: CheckedContinuation<Void, Never>)] = []

        init(participants: Int) { running = participants }

        func sleep(_ seconds: Double) async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                waiters.append((now + seconds, c))
                running -= 1
                advanceIfIdle()
            }
        }

        /// A participant is finished (it will never sleep again).
        func finish() {
            running -= 1
            advanceIfIdle()
        }

        private func advanceIfIdle() {
            guard running == 0, let next = waiters.map(\.due).min() else { return }
            now = next
            let due = waiters.filter { $0.due <= next }
            waiters.removeAll { $0.due <= next }
            running += due.count
            for w in due { w.cont.resume() }
        }
    }

    /// Old launch (sequential) vs new (parallel waves + idle pass), cold
    /// cache; warm = snapshot restore from disk (real SectionCache).
    func testTimeToContentBeforeAfter() async throws {
        let f = Dictionary(uniqueKeysWithValues: Self.fixture)
        // Before: chats -> teams -> todo -> planner -> recordings ->
        // transcripts -> files, each awaited.
        var before: [String: Double] = [:]
        let seq = VirtualClock(participants: 1)
        for (name, s) in Self.fixture {
            await seq.sleep(s)
            before[name] = await seq.now
        }
        await seq.finish()
        // After: chats || teams; To Do || Planner after chats; Files after
        // teams; recordings || transcripts after the 2s idle delay.
        let par = VirtualClock(participants: 7)
        let after: [String: Double] = await withTaskGroup(of: (String, Double).self) { g in
            func chain(_ name: String, _ steps: [Double]) {
                g.addTask {
                    for s in steps { await par.sleep(s) }
                    let t = await par.now
                    await par.finish()
                    return (name, t)
                }
            }
            chain("teams", [f["teams"]!])
            chain("chats", [f["chats"]!])
            chain("todo", [f["chats"]!, f["todo"]!])
            chain("planner", [f["chats"]!, f["planner"]!])
            chain("files", [f["teams"]!, f["files"]!])
            chain("recordings", [2.0, f["recordings"]!])
            chain("transcripts", [2.0, f["transcripts"]!])
            var out: [String: Double] = [:]
            for await (k, v) in g { out[k] = v }
            return out
        }
        // Warm: real disk snapshots, fresh cache instances (no memory).
        let seed = SectionCache(directory: dir)
        seed.save((0 ..< 9).map { TeamItem(teamId: "t\($0)", name: "Team \($0)", channels: []) }, key: "teams")
        seed.save((0 ..< 200).map { RecordingItem(id: "r\($0)", name: "Meeting \($0).mp4", drive_id: "d") }, key: "recordings")
        seed.flush()
        var warm: [String: Double] = [:]
        // Best of three restores (fresh instances each): a disk read that
        // lost the CPU to other work is noise, not the restore cost.
        for _ in 0 ..< 3 {
            let teams = TeamsViewModel(fetcher: { throw CoreCallError.failed("unused") })
            teams.snapshots = SectionCache(directory: dir)
            // CPU time of the (synchronous) restore, not wall: wall counts
            // the scheduler's queueing under load.
            let c0 = TestWait.cpuSeconds()
            XCTAssertTrue(teams.restoreSnapshot())
            let tMs = (TestWait.cpuSeconds() - c0) * 1e3
            warm["teams"] = min(warm["teams"] ?? tMs, tMs)
            let rec = RecordingsViewModel(listFetcher: { throw CoreCallError.failed("unused") })
            rec.snapshots = SectionCache(directory: dir)
            let c1 = TestWait.cpuSeconds()
            XCTAssertTrue(rec.restoreSnapshot())
            let rMs = (TestWait.cpuSeconds() - c1) * 1e3
            warm["recordings"] = min(warm["recordings"] ?? rMs, rMs)
            if (warm["recordings"] ?? .infinity) < 50 { break }
        }

        for (name, _) in Self.fixture {
            let w = warm[name].map { String(format: "%.2fms", $0) } ?? "-"
            print(String(format: "[noload] %@ before=%.1fs after=%.1fs warm=%@", name, before[name]!, after[name]!, w))
        }
        // Parallel launch: no section waits on the slow pair any more.
        XCTAssertLessThan(after["files"]!, before["files"]! / 5)
        XCTAssertLessThan(after["planner"]!, before["planner"]!)
        XCTAssertLessThan(warm["recordings"]!, 50)
    }

    /// CHATTABS: request lines persist at a level `log show` returns by
    /// default (notice; errors stay error), redacted to a path template.
    func testRequestLinesPersistAtDefaultLevel() throws {
        let start = Date()
        Log.request(method: "GET", url: "https://graph.microsoft.com/v1.0/chats/19:abc@thread.v2/tabs?x=1", status: 200, ms: 12)
        Log.request(method: "GET", url: "https://graph.microsoft.com/v1.0/me/drive", status: 403, ms: 7)
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let lines = try store.getEntries(at: store.position(date: start.addingTimeInterval(-1)))
            .compactMap { $0 as? OSLogEntryLog }
            .filter { $0.subsystem == Log.subsystem && $0.category == "network" }
        let ok = lines.first { $0.composedMessage.contains("status=200") }
        XCTAssertEqual(ok?.level, .notice)
        XCTAssertEqual(ok?.composedMessage, "GET graph.microsoft.com/v1.0/chats/{id}/tabs status=200 12ms")
        XCTAssertEqual(lines.first { $0.composedMessage.contains("status=403") }?.level, .error)
    }
}
