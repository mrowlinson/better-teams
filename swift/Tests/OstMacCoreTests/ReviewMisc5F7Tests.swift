// ReviewMisc5F7Tests — F7 row226 synthetic pins: pager timeout-vs-page
// race, restart/cancel deadline cleanup, per-conversation poll
// independence, send settle/failed mirroring with no echo. Fakes only:
// nothing reaches the service.
import Foundation
import XCTest

@testable import OstMacCore

/// Test clock that models production-clock cancellation
/// (ContinuousClock.sleep throws on cancel): cancelling a sleeper's
/// task ends its wait and drops its registration, so a leaked deadline
/// task would show up as a leftover sleeper.
final class CancellingClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by d: Duration) -> Instant { Instant(offset: offset + d) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var active = 0

    var now: Instant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }
    var sleeperCount: Int { lock.withLock { active } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        lock.withLock { active += 1 }
        defer { lock.withLock { active -= 1 } }
        while lock.withLock({ current }) < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func advance(by d: Duration) {
        lock.withLock { current = current.advanced(by: d) }
    }
}

@MainActor
final class ReviewMisc5F7Tests: XCTestCase {
    nonisolated private func chatSync(_ id: String, _ minute: Int) -> ChatItem {
        ChatItem(
            chatId: id, name: "Chat \(id)", is_group: true,
            last_message_time: String(format: "2026-09-28T08:%02d:00.000Z", minute),
            last_message_sender: nil, last_message_preview: "hi")
    }

    private func endlessList(unblock: LockedBox<Bool>) -> ChatListViewModel {
        ChatListViewModel(
            fetcher: { _ in ChatsResponse(ok: true, chats: [self.chatSync("a", 50)], next_link: "p1") },
            pageFetcher: { _ in
                // Bounded wait: unblocks when the test opens the gate;
                // the bound only caps a leaked thread if the run never starts.
                for _ in 0 ..< 30_000 {
                    if unblock.value { break }
                    Thread.sleep(forTimeInterval: 0.001)
                }
                return ChatsResponse(ok: true, chats: [self.chatSync("old", 40)], next_link: "p9")
            })
    }

    private func gatedList(gate: DispatchSemaphore) -> ChatListViewModel {
        ChatListViewModel(
            fetcher: { _ in ChatsResponse(ok: true, chats: [self.chatSync("a", 50)], next_link: "p1") },
            pageFetcher: { _ in
                gate.wait()
                return ChatsResponse(ok: true, chats: [self.chatSync("b", 10)], next_link: "p2")
            })
    }

    private func liveStore(chatID: String, transport: SendTransport) -> ConversationStore {
        let s = ConversationStore()
        s.attachLiveForTesting(chatID: chatID, ownName: "Owner")
        s.sendTransport = transport
        return s
    }

    private func boundPair(mainTransport: SendTransport) -> (PopOutStore, ConversationStore, ConversationStore) {
        let main = liveStore(chatID: "c", transport: mainTransport)
        let pops = PopOutStore()
        pops.bind(main: main)
        XCTAssertTrue(pops.pop(chatID: "c"))
        let popped = pops.store(for: "c")
        popped.attachLiveForTesting(chatID: "c", ownName: "Owner")
        return (pops, main, popped)
    }

    /// A page that lands after the timeout fired must not be counted:
    /// the run already went terminal (count, not just phase).
    func testPostTimeoutPageCannotIncrementPagesFetched() async {
        let gate = DispatchSemaphore(value: 0)
        let vm = gatedList(gate: gate)
        addTeardownBlock { gate.signal() }
        await vm.load()
        let clock = ManualClock()
        let pager = ChatFilterPager(maxPages: 2, timeout: .seconds(10), clock: clock)
        pager.start(vm) { 0 }
        let untilOK1 = await TestWait.until { clock.sleeperCount == 1 }
        XCTAssertTrue(untilOK1, "timeout armed")
        clock.advance(by: .seconds(10))
        let untilOK2 = await TestWait.until { pager.phase == .finished }
        XCTAssertTrue(untilOK2, "terminal at 10 s")
        gate.signal() // the late page lands with more history
        let untilOK3 = await TestWait.until { vm.chats.count == 2 }
        XCTAssertTrue(untilOK3, "late page landed")
        let untilOK4 = await TestWait.until { !vm.isLoadingMore }
        XCTAssertTrue(untilOK4, "page fetch done")
        await Task.yield()
        XCTAssertEqual(pager.pagesFetched, 0, "post-terminal page is not counted")
        XCTAssertEqual(pager.phase, .finished)
    }

    /// Restart and cancel drop the armed deadline sleeper: no run
    /// piles another 10 s sleeper onto the clock.
    func testSupersededRunsLeaveNoDeadlineSleeper() async {
        let clock = CancellingClock()
        // Start → pages finish → the deadline sleeper dies with the run.
        // Pages wait on a flag: instant pages would arm and finish the
        // run between polls, so nothing observable would stay armed.
        let unblock = LockedBox(false)
        let vm = endlessList(unblock: unblock)
        await vm.load()
        let pager = ChatFilterPager(maxPages: 2, timeout: .seconds(10), clock: clock)
        pager.start(vm) { 0 }
        let untilOK5 = await TestWait.until { clock.sleeperCount == 1 }
        XCTAssertTrue(untilOK5, "timeout armed")
        unblock.value = true
        let untilOK6 = await TestWait.until { pager.phase == .finished }
        XCTAssertTrue(untilOK6, "pages finished")
        let untilOK7 = await TestWait.until { clock.sleeperCount == 0 }
        XCTAssertTrue(untilOK7, "finished run holds no sleeper")
        // Restart after finish: exactly one sleeper, never two.
        unblock.value = false
        pager.start(vm) { 0 }
        let untilOK8 = await TestWait.until { clock.sleeperCount == 1 }
        XCTAssertTrue(untilOK8, "restart rearms once")
        unblock.value = true
        let untilOK9 = await TestWait.until { pager.phase == .finished }
        XCTAssertTrue(untilOK9, "restart finished")
        let untilOK10 = await TestWait.until { clock.sleeperCount == 0 }
        XCTAssertTrue(untilOK10, "restart holds no sleeper after finish")
        // Cancel while armed drops the sleeper at once.
        let gate = DispatchSemaphore(value: 0)
        let gated = gatedList(gate: gate)
        addTeardownBlock { gate.signal() }
        await gated.load()
        pager.start(gated) { 0 }
        let untilOK11 = await TestWait.until { clock.sleeperCount == 1 && gated.isLoadingMore }
        XCTAssertTrue(untilOK11, "page in flight")
        pager.cancel()
        XCTAssertEqual(pager.phase, .idle)
        let untilOK12 = await TestWait.until { clock.sleeperCount == 0 }
        XCTAssertTrue(untilOK12, "cancel drops the sleeper")
    }

    /// Main busy must not gate pop-out polls: each conversation polls
    /// on its own cadence + busy gate.
    func testPerConversationPollsAreIndependent() {
        var now = Date()
        let poller = OpenChatPoller(now: { now })
        // A loading main timeline refuses on its own gate...
        XCTAssertFalse(poller.shouldPoll(chatID: "main", visible: true, busy: true))
        // ...while a popped window still polls on its own slot.
        XCTAssertTrue(poller.shouldPoll(chatID: "pop", visible: true, busy: false))
        // Each slot spends its own cadence: immediate re-poll refuses...
        XCTAssertFalse(poller.shouldPoll(chatID: "pop", visible: true, busy: false))
        // ...until the hot interval passes; the never-fired main slot is due too.
        now = now.addingTimeInterval(3)
        XCTAssertTrue(poller.shouldPoll(chatID: "pop", visible: true, busy: false))
        XCTAssertTrue(poller.shouldPoll(chatID: "main", visible: true, busy: false))
        // A hidden window never polls, even when due.
        now = now.addingTimeInterval(30)
        XCTAssertFalse(poller.shouldPoll(chatID: "pop", visible: false, busy: false))
    }

    /// POST-response settle reaches the popped copy with no echo: the
    /// mirror no longer sits at Sending.
    func testSettleMirrorsToPopoutWithoutEcho() async {
        let (pops, main, popped) = boundPair(mainTransport: SendTransport(
            post: { _ in "S1" },
            find: { _, _ in nil }))
        main.send(text: "hello")
        XCTAssertEqual(popped.messages.count, 1, "optimistic bubble mirrors at once")
        XCTAssertTrue(popped.messages[0].id.hasPrefix("pending-"))
        let cmid = main.messages[0].clientMessageID
        let untilOK13 = await TestWait.until { !main.messages[0].id.hasPrefix("pending-") }
        XCTAssertTrue(untilOK13, "main settles")
        XCTAssertEqual(main.messages.map(\.id), ["S1"])
        let untilOK14 = await TestWait.until { !popped.messages[0].id.hasPrefix("pending-") }
        XCTAssertTrue(untilOK14, "mirror settles with no echo")
        XCTAssertEqual(popped.messages.map(\.id), ["S1"])
        XCTAssertEqual(popped.messages[0].clientMessageID, cmid)
        XCTAssertTrue(popped.failedIDs.isEmpty)
        XCTAssertTrue(pops.isPopped(chatID: "c"))
    }

    /// POST failure flags the popped copy with no echo: the mirror
    /// shows the failure instead of stuck-Sending.
    func testFailedFlagMirrorsToPopoutWithoutEcho() async {
        struct Boom: Error {}
        let (pops, main, popped) = boundPair(mainTransport: SendTransport(
            post: { _ in throw Boom() },
            find: { _, _ in nil }))
        main.send(text: "hello")
        XCTAssertEqual(popped.messages.count, 1, "optimistic bubble mirrors at once")
        var mainFlagged = false
        for _ in 0..<200 {
            if !main.failedIDs.isEmpty { mainFlagged = true; break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(mainFlagged, "main flags the failure")
        XCTAssertEqual(main.messages.count, 1, "failed bubble stays for Retry")
        var mirrorFlagged = false
        for _ in 0..<200 {
            if !popped.failedIDs.isEmpty { mirrorFlagged = true; break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(mirrorFlagged, "mirror flags the failure")
        XCTAssertEqual(popped.failedIDs, main.failedIDs, "same bubble flagged by id")
        XCTAssertTrue(popped.messages[0].id.hasPrefix("pending-"), "failed bubble stays, flagged")
        XCTAssertTrue(pops.isPopped(chatID: "c"))
    }
}
