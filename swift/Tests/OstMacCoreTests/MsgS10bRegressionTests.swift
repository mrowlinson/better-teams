// MsgS10bRegressionTests — message.md §10 bullets 7-12 remainders.
// Store generations, parser strictness, matcher cache, bulk history.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS10bRegressionTests: XCTestCase {
    // MARK: - ChannelWorkflowsStore (§10.8)

    private final class ScriptedAPI: ChannelWorkflowsAPI, @unchecked Sendable {
        let lock = NSLock()
        var listed: [ChannelWorkflow]
        var templatesResult: Result<[WorkflowTemplate], Error>?
        var addCalls = 0
        var listCalls = 0
        var addEntered = false
        var addEntryWaiters: [CheckedContinuation<Void, Never>] = []
        var addGates: [CheckedContinuation<Void, Never>] = []
        var holdFirstAdd = false
        var listEntered = false
        var listEntryWaiters: [CheckedContinuation<Void, Never>] = []
        var listGates: [CheckedContinuation<Void, Never>] = []
        var holdFirstList = false
        var runImpl: ((String) throws -> ChannelWorkflow)?

        init(listed: [ChannelWorkflow]) { self.listed = listed }

        func waitForAddEntry() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.withLock {
                    if addEntered { c.resume() } else { addEntryWaiters.append(c) }
                }
            }
        }

        func releaseAdds() {
            let gs = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                let gs = addGates; addGates = []; return gs
            }
            for g in gs { g.resume() }
        }

        func waitForListEntry() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.withLock {
                    if listEntered { c.resume() } else { listEntryWaiters.append(c) }
                }
            }
        }

        func releaseLists() {
            let gs = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                let gs = listGates; listGates = []; return gs
            }
            for g in gs { g.resume() }
        }

        func list(teamID: String, channelID: String) async throws -> [ChannelWorkflow] {
            let call = lock.withLock { () -> Int in
                listCalls += 1
                listEntered = true
                for w in listEntryWaiters { w.resume() }
                listEntryWaiters = []
                return listCalls
            }
            if holdFirstList, call == 1 {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    lock.withLock { listGates.append(c) }
                }
            }
            return lock.withLock { listed }
        }

        func templates() async throws -> [WorkflowTemplate] {
            if let r = lock.withLock({ templatesResult }) {
                switch r {
                case .success(let t): return t
                case .failure(let e): throw e
                }
            }
            return DemoWorkflowsAPI.catalog
        }

        func add(template: WorkflowTemplate, teamID: String, channelID: String) async throws -> ChannelWorkflow {
            let call = lock.withLock { () -> Int in
                addCalls += 1
                addEntered = true
                for w in addEntryWaiters { w.resume() }
                addEntryWaiters = []
                return addCalls
            }
            if holdFirstAdd, call == 1 {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    lock.withLock { addGates.append(c) }
                }
            }
            return ChannelWorkflow(id: "new-\(call)", name: template.name, trigger: template.trigger)
        }

        func setEnabled(_ enabled: Bool, workflowID: String) async throws -> ChannelWorkflow {
            var w = lock.withLock { listed }.first(where: { $0.id == workflowID })!
            w.isEnabled = enabled
            return w
        }

        func run(workflowID: String) async throws -> ChannelWorkflow {
            if let impl = lock.withLock({ runImpl }) { return try impl(workflowID) }
            return lock.withLock { listed }.first(where: { $0.id == workflowID })!
        }
    }

    private func wf(_ id: String) -> ChannelWorkflow {
        ChannelWorkflow(id: id, name: "n\(id)", trigger: "t")
    }

    func testTemplateFailureKeepsListAndReportsDistinctError() async {
        let api = ScriptedAPI(listed: [wf("a"), wf("b")])
        api.lock.withLock {
            api.templatesResult = .failure(ChannelWorkflowsError.failed("catalog down"))
        }
        let store = ChannelWorkflowsStore(api: api, teamID: "t", channelID: "c")
        await store.load()
        XCTAssertEqual(store.state, .loaded, "list failure and catalog failure are distinct")
        XCTAssertEqual(store.workflows.map(\.id), ["a", "b"])
        XCTAssertTrue(store.templates.isEmpty)
        XCTAssertEqual(store.templatesError, "catalog down")
        XCTAssertNil(store.actionError)
    }

    func testAddHasReentryGuard() async {
        let api = ScriptedAPI(listed: [])
        api.lock.withLock { api.holdFirstAdd = true }
        let store = ChannelWorkflowsStore(api: api, teamID: "t", channelID: "c")
        await store.load()
        let t = DemoWorkflowsAPI.catalog[0]
        let first = Task { await store.add(t) }
        await api.waitForAddEntry()
        // Second add while the first is in flight: refused, no API call.
        await store.add(t)
        XCTAssertEqual(api.lock.withLock { api.addCalls }, 1)
        XCTAssertTrue(store.adding)
        api.releaseAdds()
        await first.value
        XCTAssertEqual(api.lock.withLock { api.addCalls }, 1)
        XCTAssertEqual(store.workflows.count, 1)
        XCTAssertFalse(store.adding)
    }

    func testFailedRunMergesByIDPreservingNewerLocals() async {
        let api = ScriptedAPI(listed: [wf("a"), wf("b")])
        let store = ChannelWorkflowsStore(api: api, teamID: "t", channelID: "c")
        await store.load()
        await store.add(DemoWorkflowsAPI.catalog[0])
        XCTAssertEqual(store.workflows.count, 3)
        // The failed run still records its attempt server-side.
        api.lock.withLock {
            api.runImpl = { id in
                var w = ChannelWorkflow(id: id, name: "n\(id)", trigger: "t")
                w.lastRunSucceeded = false
                let a = ChannelWorkflow(id: "a", name: "na", trigger: "t")
                api.lock.withLock { api.listed = [a, w] }
                throw ChannelWorkflowsError.failed("boom")
            }
        }
        await store.run("b")
        XCTAssertNotNil(store.actionError)
        XCTAssertEqual(store.state, .loaded)
        // Merged by ID: the failed row reflects the attempt, the newer
        // local row the refresh predates is untouched.
        XCTAssertEqual(store.workflows.count, 3)
        XCTAssertEqual(store.workflows.first { $0.id == "b" }?.lastRunSucceeded, false)
        XCTAssertNotNil(store.workflows.first { $0.id.hasPrefix("new-") })
    }

    func testStaleLoadNeverPublishes() async {
        let api = ScriptedAPI(listed: [wf("old")])
        api.lock.withLock { api.holdFirstList = true }
        let store = ChannelWorkflowsStore(api: api, teamID: "t", channelID: "c")
        let first = Task { await store.load() }
        await api.waitForListEntry()
        api.lock.withLock { api.listed = [self.wf("new")] }
        await store.load()
        XCTAssertEqual(store.workflows.map(\.id), ["new"])
        // Release the stale load; it must not publish over the newer one.
        api.releaseLists()
        await first.value
        XCTAssertEqual(store.workflows.map(\.id), ["new"])
        XCTAssertEqual(store.state, .loaded)
    }

    // MARK: - parse/parseMentionActivity (§10.10)

    func testParseMentionActivityThrowsOnMalformed() {
        XCTAssertThrowsError(try ChatListSeed.parseMentionActivity(Data("nope".utf8)))
        XCTAssertThrowsError(try ChatListSeed.parseMentionActivity(Data("{}".utf8)))
    }

    func testParseMentionActivityEmptyPageSucceedsEmpty() throws {
        let acts = try ChatListSeed.parseMentionActivity(Data(#"{"messages":[]}"#.utf8))
        XCTAssertTrue(acts.isEmpty)
    }

    func testParseMentionActivityRejectsBoolIDs() throws {
        let feed = #"""
        {"messages":[
          {"id":"1","properties":{"isread":"false","activity":{"activityType":"mentionInChat",
            "sourceThreadId":"19:a@thread.v2","sourceMessageId":true}}},
          {"id":"2","properties":{"isread":"false","activity":{"activityType":"mentionInChat",
            "sourceThreadId":"19:b@thread.v2","sourceMessageId":"1760000100000"}}}
        ]}
        """#
        let acts = try ChatListSeed.parseMentionActivity(Data(feed.utf8))
        XCTAssertEqual(acts.map(\.chatID), ["19:b@thread.v2"], "bool id skips the item, keeps the page")
    }

    func testActivityFeedSkipsBoolTypedItemsKeepsSiblings() throws {
        let feed = #"""
        {"messages":[
          {"id":"10","originalarrivaltime":"2026-09-25T12:00:00Z",
           "properties":{"isread":"false","activity":{"activityType":true,
             "sourceThreadId":"19:a@thread.v2","sourceMessageId":"9",
             "activityId":"n1","activityTimestamp":"2026-09-25T12:00:00Z"}}},
          {"id":"11","originalarrivaltime":"2026-09-25T12:00:00Z",
           "properties":{"isread":"false","activity":{"activityType":"mentionInChat",
             "sourceThreadId":"19:b@thread.v2","sourceMessageId":"8",
             "activityId":"n2","activityTimestamp":"2026-09-25T12:00:00Z",
             "messagePreview":"hi","sourceUserImDisplayName":"Liam"}}}
        ]}
        """#
        let rows = try ActivityFeed.parse(Data(feed.utf8))
        XCTAssertEqual(rows.map(\.chatID), ["19:b@thread.v2"])
    }

    // MARK: - KeywordMatcher cache (§10.12)

    func testMatcherCacheReusesCompilation() {
        let a = KeywordMatcher.cached(keywords: ["outage", "re:sev-?\\d+"])
        let b = KeywordMatcher.cached(keywords: ["outage", "re:sev-?\\d+"])
        XCTAssertEqual(a, b)
        XCTAssertTrue(a.contains("OUTAGE in prod"))
        XCTAssertTrue(a.contains("sev123 firing"))
        XCTAssertFalse(a.contains("all quiet"))
    }

    func testEffectiveRulesShareCachedMatchers() {
        let cfg = RulesConfig.default
        let e1 = cfg.effective(forChat: "General")
        let e2 = cfg.effective(forChat: "General")
        XCTAssertEqual(e1.allowMatcher, e2.allowMatcher)
        XCTAssertEqual(e1.blockMatcher, e2.blockMatcher)
    }

    // MARK: - noteHistory bulk (§10.9)

    private func mention(_ id: String, _ ts: String) -> ChatMessage {
        ChatMessage(
            id: id, sender: "Doe, Jane", timestamp: ts, content: "hi",
            raw: "<at>Smith, Alex</at> hi")
    }

    func testNoteHistoryBulkMergesOnce() {
        let name = "test-s10b-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let s = ActivityStore(defaults: defaults)
        s.noteHistory(
            chatID: "19:c@thread.v2",
            messages: [mention("m1", "2026-09-25T12:00:00Z")],
            ownName: "Smith, Alex", chatName: "General")
        XCTAssertEqual(s.visibleItems.count, 1)
        // Batch with one known id (never resurrects/duplicates) and two
        // new ones: single merge, newest-first, one persist.
        s.noteHistory(
            chatID: "19:c@thread.v2",
            messages: [
                mention("m1", "2026-09-25T12:00:00Z"),
                mention("m2", "2026-09-25T12:02:00Z"),
                mention("m3", "2026-09-25T12:01:00Z"),
                mention("m2", "2026-09-25T12:02:00Z"),
            ],
            ownName: "Smith, Alex", chatName: "General")
        XCTAssertEqual(s.visibleItems.map(\.messageID), ["m2", "m3", "m1"])
        // Persisted in one write: reload sees the same rows.
        let reloaded = ActivityStore(defaults: defaults)
        XCTAssertEqual(reloaded.visibleItems.map(\.messageID), ["m2", "m3", "m1"])
    }
}
