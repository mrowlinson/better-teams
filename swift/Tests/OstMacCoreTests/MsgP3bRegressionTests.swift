// MsgP3bRegressionTests.swift — msg-p3b lane (message.md Part 2 §3,
// High rows 4-6): refresh flight/freshness, seek verdicts, thread-reset
// currency, and reaction ownership. Fails on the unfixed tree (each test
// names the defect it pins), passes on the fixed tree.
import Foundation
import XCTest

@testable import OstMacCore

private func p3bMsg(_ id: String) -> ChatMessage {
    ChatMessage(id: id, sender: "Pat", timestamp: "2020-01-01T00:00:00Z", content: "x")
}

private func p3bPage(_ ids: [String], token: String?) -> MessagesResponse {
    MessagesResponse(ok: true, chat_id: "c", messages: ids.map(p3bMsg), page_token: token)
}

/// Scripted core runner: whoami "Me"; page calls pop `pages` (default
/// empty/end); other calls run for real. `parkNext` parks the next call on
/// `gate`, then throws (a slow failing server). `done` counts handed-back
/// calls. No network.
private final class P3bRunner: AccountCoreRunner, @unchecked Sendable {
    let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _calls = 0
    private var _done = 0
    var pages: [MessagesResponse] = []
    var parkNext = false
    var calls: Int { lock.withLock { _calls } }
    var done: Int { lock.withLock { _done } }

    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        if T.self == String.self { return "Me" as! T }
        lock.withLock { _calls += 1 }
        if lock.withLock({ parkNext }) {
            lock.withLock { parkNext = false }
            gate.wait()
            lock.withLock { _done += 1 }
            throw URLError(.timedOut)
        }
        if T.self != MessagesResponse.self { return try op() }
        let next = lock.withLock { pages.isEmpty ? p3bPage([], token: nil) : pages.removeFirst() }
        lock.withLock { _done += 1 }
        return next as! T
    }
}

/// Endless cursor: every page carries two fresh ids and a next token, so a
/// seek that never finds its id always has pages remaining.
private final class P3bPagerRunner: AccountCoreRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _pages = 0
    var pages: Int { lock.withLock { _pages } }

    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        if T.self == String.self { return "Me" as! T }
        if T.self != MessagesResponse.self { return try op() }
        let n = lock.withLock { _pages += 1; return _pages }
        return p3bPage(["pg\(n)-a", "pg\(n)-b"], token: "tok\(n)") as! T
    }
}

/// Delete wire that parks its first send on a gate, then succeeds.
private final class P3bHoldWire: @unchecked Sendable {
    let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private(set) var calls = 0
    private var _done = 0
    var done: Int { lock.withLock { _done } }

    func send(_ chat: String, _ id: String) throws {
        lock.withLock { calls += 1 }
        gate.wait()
        lock.withLock { _done += 1 }
    }
}

@MainActor
final class MsgP3bRegressionTests: XCTestCase {
    private func live(
        messages: [ChatMessage] = [], ownName: String? = "Me", ownID: String? = nil
    ) -> ConversationStore {
        let s = ConversationStore()
        s.attachLiveForTesting(chatID: "c", messages: messages, ownName: ownName, ownID: ownID)
        return s
    }

    private func settle(_ s: ConversationStore, _ extra: (() -> Bool)? = nil) async -> Bool {
        await TestWait.until(ceiling: 10) {
            !s.loading && !s.refreshing && !s.loadingMore && (extra?() ?? true)
        }
    }

    // MARK: - Row 4: refresh flight ownership vs result freshness

    /// A quiet poll that supersedes the loud flight owns the spinner: the
    /// loud defer was disowned by the shared freshness bump, so the
    /// newest flight to finish must clear `refreshing`.
    func testQuietSupersedingLoudClearsRefreshing() async {
        let runner = P3bRunner()
        runner.pages = [p3bPage(["fresh"], token: nil)]
        runner.parkNext = true
        let s = live(messages: [p3bMsg("base")])
        s.coreRunner = runner
        s.refresh() // loud parks on the gate
        let loudStarted = await TestWait.until(ceiling: 5) { runner.calls == 1 }
        XCTAssertTrue(loudStarted, "loud refresh never started")
        s.refresh(quiet: true) // newer quiet lands while loud is parked
        let quietLanded = await TestWait.until(ceiling: 5) { runner.done == 1 }
        XCTAssertTrue(quietLanded, "quiet poll never landed")
        XCTAssertEqual(s.messages.map(\.id), ["base", "fresh"])
        XCTAssertFalse(s.refreshing, "newest flight owns the spinner")
        runner.gate.signal() // the older loud lands late: dropped, silent
        let loudDone = await TestWait.until(ceiling: 5) { runner.done == 2 }
        XCTAssertTrue(loudDone, "loud refresh never returned")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(s.messages.map(\.id), ["base", "fresh"], "older loud never overwrites")
        XCTAssertFalse(s.refreshing)
    }

    /// A skipped quiet poll (one already in flight) consumes no empty-chat
    /// budget: only polls that actually run count.
    func testSkippedQuietPollConsumesNoBudget() async {
        let runner = P3bRunner()
        runner.parkNext = true
        let s = live() // empty chat
        s.coreRunner = runner
        s.refresh(quiet: true)
        let firstStarted = await TestWait.until(ceiling: 5) { runner.calls == 1 }
        XCTAssertTrue(firstStarted, "first quiet poll never started")
        s.refresh(quiet: true) // skipped: one already in flight
        runner.gate.signal()
        let firstDone = await TestWait.until(ceiling: 5) { runner.done == 1 }
        XCTAssertTrue(firstDone, "first quiet poll never landed")
        // Budget left after the one real poll: maxEmptyQuietPolls - 1.
        for _ in 0..<(ConversationStore.maxEmptyQuietPolls - 1) {
            let d = runner.done
            s.refresh(quiet: true)
            let ran = await TestWait.until(ceiling: 5) { runner.done == d + 1 }
            XCTAssertTrue(ran, "bounded quiet poll never ran")
        }
        let calls = runner.calls
        s.refresh(quiet: true) // budget exhausted: no call
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(runner.calls, calls, "exhausted budget polls nothing")
        XCTAssertEqual(calls, ConversationStore.maxEmptyQuietPolls)
    }

    /// A background poll never races an in-flight seek chain.
    func testQuietPollBailsWhileSeekPages() async {
        let runner = P3bRunner()
        runner.pages = [p3bPage(["m0"], token: "tok0")]
        let s = live(messages: [p3bMsg("m0")])
        s.coreRunner = runner
        s.open(chatID: "c")
        let opened = await settle(s)
        XCTAssertTrue(opened, "open never settled")
        runner.parkNext = true
        s.seek(messageID: "missing") // parks its first page; loadingMore on
        XCTAssertTrue(s.loadingMore)
        s.refresh(quiet: true) // must not race the chain
        try? await Task.sleep(nanoseconds: 150_000_000)
        // Calls so far: open's whoami + newest page + the parked seek page.
        XCTAssertEqual(runner.calls, 3, "quiet poll races a seek chain")
        runner.gate.signal() // release the parked seek page (fails: error, no verdict)
        let seekDone = await TestWait.until(ceiling: 5) { !s.loadingMore }
        XCTAssertTrue(seekDone, "seek never settled")
    }

    // MARK: - Row 4: seek cap with a remaining cursor is not a miss

    func testSeekCapWithCursorIsNoVerdict() async {
        let runner = P3bPagerRunner()
        let s = live(messages: [p3bMsg("m0")])
        s.coreRunner = runner
        s.open(chatID: "c")
        let opened = await settle(s)
        XCTAssertTrue(opened, "open never settled")
        let openCalls = runner.pages
        s.seek(messageID: "missing")
        let seekDone = await TestWait.until(ceiling: 10) { !s.loadingMore }
        XCTAssertTrue(seekDone, "seek never settled")
        XCTAssertEqual(
            runner.pages - openCalls, ConversationStore.seekMaxPages, "seek must page to the cap")
        XCTAssertEqual(s.seekAttempts, 1)
        XCTAssertEqual(s.seekLanded, 0)
        XCTAssertEqual(s.seekMissed, 0, "a remaining cursor is not proof of absence")
        XCTAssertNil(s.jumpMissedID)
    }

    func testOpenSeekCapWithCursorIsNoVerdict() async {
        let runner = P3bPagerRunner()
        let s = live()
        s.coreRunner = runner
        s.open(chatID: "c", seekMessageID: "missing")
        let settled = await settle(s)
        XCTAssertTrue(settled, "open+seek never settled")
        // 1 newest page (2020 stamps cover the window at once) + seekMaxPages.
        XCTAssertEqual(runner.pages, 1 + ConversationStore.seekMaxPages)
        XCTAssertEqual(s.seekAttempts, 1)
        XCTAssertEqual(s.seekLanded, 0)
        XCTAssertEqual(s.seekMissed, 0, "a remaining cursor is not proof of absence")
        XCTAssertNil(s.jumpMissedID)
    }

    // MARK: - Row 5: changed-thread reset + completion currency

    /// A changed open drops in-flight edit claims: the orphaned failure
    /// stays silent and rewrites nothing on the new thread.
    func testChangedOpenDropsInFlightEditSilently() async {
        let runner = P3bRunner()
        runner.pages = [p3bPage([], token: nil)]
        runner.parkNext = true
        let own = ChatMessage(id: "m1", sender: "Me", timestamp: "t", content: "orig", isOwn: true)
        let s = live(messages: [own])
        s.coreRunner = runner
        s.edit(messageID: "m1", text: "v2")
        let editStarted = await TestWait.until(ceiling: 5) { runner.calls == 1 }
        XCTAssertTrue(editStarted, "edit never started")
        s.open(chatID: "other") // changed thread: pending claims die here
        let reopened = await TestWait.until(ceiling: 5) { !s.loading }
        XCTAssertTrue(reopened, "reopen never settled")
        XCTAssertNil(s.error)
        runner.gate.signal() // the orphaned edit fails late
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(s.error, "an obsolete edit stays silent")
        XCTAssertTrue(s.messages.isEmpty)
    }

    /// showDemo invalidates prior live work: generation bump + full reset.
    func testShowDemoInvalidatesInFlightEdit() async {
        let runner = P3bRunner()
        runner.parkNext = true
        let own = ChatMessage(id: "m1", sender: "Me", timestamp: "t", content: "orig", isOwn: true)
        let s = live(messages: [own])
        s.coreRunner = runner
        s.edit(messageID: "m1", text: "v2")
        let editStarted = await TestWait.until(ceiling: 5) { runner.calls == 1 }
        XCTAssertTrue(editStarted, "edit never started")
        s.showDemo(chatID: "demo-x", chatName: "D", messages: [p3bMsg("d1")])
        XCTAssertEqual(s.messages.map(\.id), ["d1"])
        runner.gate.signal() // the orphaned edit fails late
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(s.error, "an obsolete edit stays silent after showDemo")
        XCTAssertEqual(s.messages.map(\.id), ["d1"], "demo thread untouched by live work")
    }

    /// A confirmed delete on the old thread fires nothing after a switch:
    /// no index drop, no fade into the new session.
    func testConfirmedDeleteAfterSwitchConfirmsNothing() async {
        let runner = P3bRunner()
        runner.pages = [p3bPage(["b1"], token: nil)]
        let wire = P3bHoldWire()
        let own = ChatMessage(id: "m1", sender: "Me", timestamp: "t", content: "bye", isOwn: true)
        let s = live(messages: [own])
        s.deleteTransport = { chat, id in try wire.send(chat, id) }
        var fired: [(String, String)] = []
        s.onDelete = { fired.append(($0, $1)) }
        s.coreRunner = runner
        s.deleteMessage(id: "m1")
        let deleteStarted = await TestWait.until(ceiling: 5) { wire.calls == 1 }
        XCTAssertTrue(deleteStarted, "delete never started")
        s.open(chatID: "b") // switch before the confirm lands
        let reopened = await TestWait.until(ceiling: 5) { !s.loading }
        XCTAssertTrue(reopened, "reopen never settled")
        wire.gate.signal()
        let confirmed = await TestWait.until(ceiling: 5) { wire.done == 1 }
        XCTAssertTrue(confirmed, "delete never confirmed")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(fired.isEmpty, "old-thread confirm fires nothing after a switch")
        XCTAssertNil(s.error)
        XCTAssertEqual(s.messages.map(\.id), ["b1"])
    }

    /// A forward that fails after a switch reports nothing on the new thread.
    func testForwardFailureAfterSwitchStaysSilent() async {
        let runner = P3bRunner()
        runner.pages = [p3bPage([], token: nil)]
        runner.parkNext = true
        let s = live(messages: [p3bMsg("m1")])
        s.coreRunner = runner
        s.forward(p3bMsg("m1"), toChatID: "dest")
        let forwardStarted = await TestWait.until(ceiling: 5) { runner.calls == 1 }
        XCTAssertTrue(forwardStarted, "forward never started")
        s.open(chatID: "b") // switch before the failure lands
        let reopened = await TestWait.until(ceiling: 5) { !s.loading }
        XCTAssertTrue(reopened, "reopen never settled")
        runner.gate.signal()
        // done counts the open's page (1) plus the released forward (2).
        let forwardDone = await TestWait.until(ceiling: 5) { runner.done == 2 }
        XCTAssertTrue(forwardDone, "forward never returned")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertNil(s.error, "a superseded forward stays silent")
        XCTAssertNil(s.lastForward, "old forward never repopulates the new session")
        XCTAssertTrue(s.messages.isEmpty)
    }

    // MARK: - Row 6: reaction ownership

    /// A first local add seeds the session hold from the server list, so
    /// other emoji the server already holds for us stay held.
    func testFirstLocalAddKeepsServerHeldEmoji() {
        let s = ConversationStore.demo()
        let me = ConversationStore.demoOwnerID
        let row = ChatMessage(
            id: "m1", sender: "Pat", timestamp: "t", content: "hi",
            reactions: [ReactionCount(
                emoji: "❤️", count: 2,
                reactors: [Reactor(id: "8:orgid:peer-1", name: "Peer"), Reactor(id: me, name: "Me")])])
        s.showDemo(chatID: "demo-r", chatName: "R", messages: [row])
        s.react(messageID: "m1", emoji: "👍")
        XCTAssertTrue(s.hasOwnReaction(messageID: "m1", emoji: "👍"))
        XCTAssertTrue(
            s.hasOwnReaction(messageID: "m1", emoji: "❤️"),
            "first add must not mask server-held emoji")
        XCTAssertEqual(s.messages[0].reactions.first(where: { $0.emoji == "❤️" })?.count, 2)
    }

    /// Partial server lists (counts without names) never refute a hold,
    /// and a failed removal restores the captured ownership.
    func testFailedRemovalKeepsPartialHold() async {
        let me = "8:orgid:me-1"
        let peer = Reactor(id: "8:orgid:peer-1", name: "Peer")
        let row = ChatMessage(
            id: "m1", sender: "A", timestamp: "t", content: "hi",
            reactions: [ReactionCount(emoji: "👍", count: 2, reactors: [peer])])
        let s = live(messages: [row], ownID: me)
        // Server names us (complete): session hold, no op in flight.
        s.applyReactions(
            id: "m1",
            reactions: [ReactionCount(
                emoji: "👍", count: 2, reactors: [peer, Reactor(id: me, name: "Me")])])
        XCTAssertTrue(s.hasOwnReaction(messageID: "m1", emoji: "👍"))
        // Name lost but counts kept: partial = unknown, not absent.
        s.applyReactions(
            id: "m1", reactions: [ReactionCount(emoji: "👍", count: 2, reactors: [peer])])
        XCTAssertTrue(
            s.hasOwnReaction(messageID: "m1", emoji: "👍"),
            "partial lists never refute a hold")
        let runner = P3bRunner()
        runner.parkNext = true
        s.coreRunner = runner
        s.removeReaction(messageID: "m1", emoji: "👍")
        let removeStarted = await TestWait.until(ceiling: 5) { runner.calls == 1 }
        XCTAssertTrue(removeStarted, "remove never started")
        runner.gate.signal()
        let failed = await TestWait.until(ceiling: 5) { s.error != nil }
        XCTAssertTrue(failed, "remove must fail")
        XCTAssertEqual(
            s.messages[0].reactions,
            [ReactionCount(emoji: "👍", count: 2, reactors: [peer])])
        XCTAssertTrue(
            s.hasOwnReaction(messageID: "m1", emoji: "👍"),
            "failed removal restores captured ownership")
    }

    /// Removing a server-held emoji with several reactors drops our own
    /// reactor entry; without a known owner the list is untouched.
    func testMultiReactorRemovalStripsOwnEntry() {
        let me = "8:orgid:me-1"
        let out = ConversationStore.withReactionRemoved(
            [ReactionCount(
                emoji: "👍", count: 3,
                reactors: [Reactor(id: me, name: "Me"), Reactor(id: "8:orgid:p1"),
                           Reactor(id: "8:orgid:p2")])],
            emoji: "👍", ownID: me)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].count, 2)
        XCTAssertFalse(out[0].reactors.map(\.id).contains(me))
        let kept = ConversationStore.withReactionRemoved(
            [ReactionCount(emoji: "👍", count: 2, reactors: [Reactor(id: me)])], emoji: "👍")
        XCTAssertEqual(kept[0].reactors.map(\.id), [me])
    }
}
