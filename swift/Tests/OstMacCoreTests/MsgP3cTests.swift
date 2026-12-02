// MsgP3cTests — message.md Part 2 §3 High rows 7-9 (msg-p3c lane):
// pop-out discard mirroring, session-bound feed dedupe reset, and the
// (chat, message) dedupe key. Fake transports + in-memory stores only.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgP3cTests: XCTestCase {
    private func liveStore(chatID: String, ownName: String = "Owner") -> ConversationStore {
        let s = ConversationStore()
        s.attachLiveForTesting(chatID: chatID, ownName: ownName)
        return s
    }

    /// Full-lifecycle mirror: discarding a failed bubble in one window
    /// removes the peer window's copy by clientMessageID.
    func testDiscardMirrorsToPeer() async {
        let cmid = "k-discard-1"
        let row = ChatMessage(
            id: "pending-k1", sender: "Me", timestamp: "t", content: "doomed",
            isOwn: true, clientMessageID: cmid)
        let pops = PopOutStore()
        let main = liveStore(chatID: "a")
        main.attachLiveForTesting(chatID: "a", messages: [row], ownName: "Owner")
        main.noteSendFailed(id: "pending-k1")
        pops.bind(main: main)
        XCTAssertTrue(pops.pop(chatID: "a"))
        let popped = pops.store(for: "a")
        popped.attachLiveForTesting(chatID: "a", messages: [row], ownName: "Owner")
        popped.noteSendFailed(id: "pending-k1")
        XCTAssertEqual(main.discardFailed(id: "pending-k1"), "doomed")
        await TestWait.until { popped.messages.isEmpty }
        XCTAssertTrue(popped.messages.isEmpty, "peer copy must go with the discard")
    }

    /// The reverse direction: a pop-out discard clears the main copy.
    func testPopoutDiscardMirrorsToMain() async {
        let cmid = "k-discard-2"
        let row = ChatMessage(
            id: "pending-k2", sender: "Me", timestamp: "t", content: "doomed",
            isOwn: true, clientMessageID: cmid)
        let pops = PopOutStore()
        let main = liveStore(chatID: "a")
        main.attachLiveForTesting(chatID: "a", messages: [row], ownName: "Owner")
        main.noteSendFailed(id: "pending-k2")
        pops.bind(main: main)
        XCTAssertTrue(pops.pop(chatID: "a"))
        let popped = pops.store(for: "a")
        popped.attachLiveForTesting(chatID: "a", messages: [row], ownName: "Owner")
        popped.noteSendFailed(id: "pending-k2")
        XCTAssertEqual(popped.discardFailed(id: "pending-k2"), "doomed")
        await TestWait.until { main.messages.isEmpty }
        XCTAssertTrue(main.messages.isEmpty, "main copy must go with the discard")
    }

    /// Peer-side discard only touches unsettled rows: a settled row
    /// that kept its key (confirmed send) stays.
    func testDiscardEchoKeepsSettledRows() {
        let s = liveStore(chatID: "a")
        s.attachLiveForTesting(
            chatID: "a",
            messages: [ChatMessage(
                id: "S1", sender: "Owner", timestamp: "t", content: "sent",
                isOwn: true, clientMessageID: "k-settled")],
            ownName: "Owner")
        s.discardEcho(clientMessageID: "k-settled")
        XCTAssertEqual(s.messages.map(\.id), ["S1"])
        s.discardEcho(clientMessageID: "")
        XCTAssertEqual(s.messages.map(\.id), ["S1"])
        s.discardEcho(clientMessageID: "unknown-key")
        XCTAssertEqual(s.messages.map(\.id), ["S1"])
    }

    /// Session boundary: after resetDedupe a re-polled backlog
    /// redelivers instead of being suppressed as the old session's.
    func testResetDedupeRedeliversBacklog() throws {
        let p = RealtimePoll(
            ok: true,
            messages: [RealtimeMessage(
                chatID: "c", msgId: "1", sender: "S", text: "hi",
                time: "t", isEdit: false)],
            resync: false, skipped: 0)
        let feed = RealtimeFeed(poll: { p })
        feed.pollInterval = 60
        let got = LockedBox(0)
        feed.subscribe { _ in got.mutate { $0 += 1 } }
        XCTAssertEqual(try feed.pollOnce().messages, 1)
        XCTAssertEqual(try feed.pollOnce().messages, 0)
        feed.resetDedupe()
        XCTAssertEqual(try feed.pollOnce().messages, 1, "post-reset backlog redelivers")
        XCTAssertEqual(got.value, 2)
    }

    /// Dedupe keys scope identity to the owning chat.
    func testDedupeKeyScopesByChat() {
        XCTAssertEqual(RealtimeFeed.dedupeKey(chatID: "a", msgId: "1"),
                       RealtimeFeed.dedupeKey(chatID: "a", msgId: "1"))
        XCTAssertNotEqual(RealtimeFeed.dedupeKey(chatID: "a", msgId: "1"),
                          RealtimeFeed.dedupeKey(chatID: "b", msgId: "1"))
    }
}
