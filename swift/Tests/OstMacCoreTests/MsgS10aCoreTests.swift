// MsgS10aCoreTests.swift — lane msg-s10a regressions (OstMacCore).
// F3: failed-run merge by ID, template failure retention, add reentry
// guard. F5: moderation baseline tracking + serialized conflicting
// writes. Fakes only: nothing reaches the service.
import XCTest

@testable import OstMacCore

/// Stub workflow source with scriptable failures (F3).
private final class MsgS10aWorkflowStub: ChannelWorkflowsAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var _rows: [ChannelWorkflow]
    private var _templatesError: String?
    private var _runError: String?
    private var _addCalls = 0
    private var _releaseAdd = false

    init(rows: [ChannelWorkflow]) { _rows = rows }

    var rows: [ChannelWorkflow] {
        get { lock.withLock { _rows } }
        set { lock.withLock { _rows = newValue } }
    }

    var templatesError: String? {
        get { lock.withLock { _templatesError } }
        set { lock.withLock { _templatesError = newValue } }
    }

    var runError: String? {
        get { lock.withLock { _runError } }
        set { lock.withLock { _runError = newValue } }
    }

    var releaseAdd: Bool {
        get { lock.withLock { _releaseAdd } }
        set { lock.withLock { _releaseAdd = newValue } }
    }

    var addCalls: Int { lock.withLock { _addCalls } }

    func list(teamID: String, channelID: String) async throws -> [ChannelWorkflow] { rows }

    func templates() async throws -> [WorkflowTemplate] {
        if let e = templatesError { throw ChannelWorkflowsError.failed(e) }
        return DemoWorkflowsAPI.catalog
    }

    func add(template: WorkflowTemplate, teamID: String, channelID: String) async throws -> ChannelWorkflow {
        lock.withLock { _addCalls += 1 }
        while !releaseAdd { await Task.yield() }
        let w = ChannelWorkflow(id: "stub-\(addCalls)", name: template.name, trigger: template.trigger)
        lock.withLock { _rows.append(w) }
        return w
    }

    func setEnabled(_ enabled: Bool, workflowID: String) async throws -> ChannelWorkflow {
        guard let i = rows.firstIndex(where: { $0.id == workflowID }) else {
            throw ChannelWorkflowsError.failed("gone")
        }
        var w = rows[i]
        w.isEnabled = enabled
        rows[i] = w
        return w
    }

    func run(workflowID: String) async throws -> ChannelWorkflow {
        if let e = runError { throw ChannelWorkflowsError.failed(e) }
        guard let i = rows.firstIndex(where: { $0.id == workflowID }) else {
            throw ChannelWorkflowsError.failed("gone")
        }
        var w = rows[i]
        w.lastRun = Date()
        w.lastRunSucceeded = true
        rows[i] = w
        return w
    }
}

@MainActor
final class MsgS10aCoreTests: XCTestCase {
    private nonisolated static func ch(_ id: String, _ name: String) -> TeamChannel {
        TeamChannel(channelId: id, name: name)
    }

    private nonisolated static let server = [
        TeamItem(teamId: "own", name: "Owned", channels: [ch("c1", "General"), ch("c2", "Builds")]),
    ]

    private func model(
        owner: @escaping @Sendable (String) throws -> Bool = { $0 == "own" },
        moderation: @escaping @Sendable (String, String) throws -> ChannelModeration = { _, _ in ChannelModeration() },
        updater: @escaping @Sendable (String, String, String?, String?) throws -> Void = { _, _, _, _ in }
    ) -> TeamsViewModel {
        TeamsViewModel(
            fetcher: { TeamsResponse(ok: true, teams: Self.server) },
            ownerCheck: owner,
            moderationFetcher: moderation,
            moderationUpdater: updater)
    }

    // MARK: - F3: store hardening

    /// A failed run merges by ID: local-only rows the read omits stay.
    func testFailedRunMergesByIDKeepsLocalRows() async {
        let stub = MsgS10aWorkflowStub(rows: [
            ChannelWorkflow(id: "w1", name: "One", trigger: "t"),
        ])
        let store = ChannelWorkflowsStore(api: stub, teamID: "t", channelID: "c")
        await store.load()
        XCTAssertEqual(store.workflows.count, 1)
        // A local-only row the source read omits (added while offline).
        stub.releaseAdd = true
        await store.add(DemoWorkflowsAPI.catalog[0])
        XCTAssertEqual(store.workflows.count, 2)
        stub.rows = [ChannelWorkflow(id: "w1", name: "One", trigger: "t",
                                      lastRun: Date(), lastRunSucceeded: false)]
        stub.runError = "boom"
        await store.run("w1")
        XCTAssertNotNil(store.actionError)
        XCTAssertEqual(store.workflows.count, 2, "local-only row survives the failed-run refresh")
        XCTAssertEqual(store.workflows.first { $0.id == "w1" }?.lastRunSucceeded, false)
    }

    /// A template-read failure keeps the known catalog.
    func testTemplateFailureKeepsKnownCatalog() async {
        let stub = MsgS10aWorkflowStub(rows: [])
        let store = ChannelWorkflowsStore(api: stub, teamID: "t", channelID: "c")
        await store.load()
        XCTAssertEqual(store.templates.count, DemoWorkflowsAPI.catalog.count)
        stub.templatesError = "boom"
        await store.load()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.templates.count, DemoWorkflowsAPI.catalog.count,
                       "failed template read must not wipe the catalog")
    }

    /// A second add while one is in flight is refused.
    func testAddReentryGuard() async {
        let stub = MsgS10aWorkflowStub(rows: [])
        let store = ChannelWorkflowsStore(api: stub, teamID: "t", channelID: "c")
        await store.load()
        let first = Task { await store.add(DemoWorkflowsAPI.catalog[0]) }
        while stub.addCalls < 1 { await Task.yield() }
        // Never `await` the reentrant add directly: without the guard it
        // enters the stub and spins, hanging the test instead of failing.
        let second = Task { await store.add(DemoWorkflowsAPI.catalog[1]) }
        var spins = 0
        while stub.addCalls < 2 && spins < 10_000 {
            await Task.yield()
            spins += 1
        }
        XCTAssertEqual(stub.addCalls, 1, "reentrant add refused while one is in flight")
        stub.releaseAdd = true
        await first.value
        await second.value
        XCTAssertEqual(store.workflows.count, 1)
    }

    // MARK: - F5: baseline + serialization

    /// A successful read marks the baseline; a failed read does not.
    func testModerationLoadedTracksBaseline() async {
        let vm = model(moderation: { _, channel in
            if channel == "c2" { return ChannelModeration(userNewMessageRestriction: "moderators") }
            throw MsgS10aFetchError.boom
        })
        await vm.load()
        await vm.refreshOwnership()
        let key = TeamsViewModel.moderationKey(teamID: "own", channelID: "c2")
        let badKey = TeamsViewModel.moderationKey(teamID: "own", channelID: "c1")
        await vm.refreshModeration(teamID: "own", channelID: "c2")
        await vm.refreshModeration(teamID: "own", channelID: "c1")
        XCTAssertTrue(vm.moderationLoaded.contains(key))
        XCTAssertFalse(vm.moderationLoaded.contains(badKey),
                       "failed read leaves no baseline (never a guessed default)")
        XCTAssertEqual(vm.moderation[key]?.posts, .moderators)
    }

    /// Conflicting writes serialize: a failed first write must not
    /// revert a newer success that landed while it was in flight.
    func testModerationWritesSerializeInOrder() async {
        let calls = LockedBox<[String]>([])
        let gate = DispatchSemaphore(value: 0)
        let vm = model(updater: { _, _, posts, _ in
            let n = calls.mutate { c -> Int in c.append(posts ?? "nil"); return c.count }
            if n == 1 {
                gate.wait()
                throw MsgS10aFetchError.boom
            }
        })
        await vm.load()
        await vm.refreshOwnership()
        let key = TeamsViewModel.moderationKey(teamID: "own", channelID: "c2")
        let first = Task { await vm.updateModeration(teamID: "own", channelID: "c2",
                                                     posts: .moderators, replies: nil) }
        while calls.value.count < 1 { await Task.yield() }
        let second = Task { await vm.updateModeration(teamID: "own", channelID: "c2",
                                                      posts: .everyone, replies: nil) }
        await Task.yield()
        gate.signal()
        let firstOK = await first.value
        let secondOK = await second.value
        XCTAssertFalse(firstOK)
        XCTAssertTrue(secondOK)
        XCTAssertEqual(calls.value, ["moderators", "everyone"])
        XCTAssertEqual(vm.moderation[key]?.posts, .everyone,
                       "a failed write must not revert a newer success")
    }
}

private enum MsgS10aFetchError: Error {
    case boom
}
