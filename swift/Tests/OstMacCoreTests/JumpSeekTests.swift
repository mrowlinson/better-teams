// JumpSeekTests.swift — gap-g9: seek verdicts (land/miss), session
// counters, and armed-miss clearing. Sync paths only (in-memory demo
// threads); paging verdicts need core and are covered by code review.
import XCTest

@testable import OstMacCore

@MainActor
final class JumpSeekTests: XCTestCase {
    private func demoStore() -> ConversationStore {
        let store = ConversationStore()
        store.showDemo(
            chatID: DemoData.repliesID, chatName: "Replies",
            messages: DemoData.messages(for: DemoData.repliesID))
        return store
    }

    func testSeekMissingWithoutCursorArmsMiss() {
        let store = demoStore()
        store.seek(messageID: "no-such-bubble")
        XCTAssertNil(store.jumpTargetID)
        XCTAssertEqual(store.jumpMissedID, "no-such-bubble")
        XCTAssertEqual(store.lastMissedID, "no-such-bubble")
        XCTAssertEqual(store.seekAttempts, 1)
        XCTAssertEqual(store.seekMissed, 1)
        XCTAssertEqual(store.seekLanded, 0)
    }

    func testSeekBlankCountsNothing() {
        let store = demoStore()
        store.seek(messageID: "no-such-bubble")
        XCTAssertNotNil(store.jumpMissedID)
        store.seek(messageID: "   ")
        XCTAssertNil(store.jumpTargetID)
        // Blank still supersedes the banner, but counts nothing.
        XCTAssertNil(store.jumpMissedID)
        XCTAssertEqual(store.seekAttempts, 1)
        XCTAssertEqual(store.seekLanded, 0)
        XCTAssertEqual(store.seekMissed, 1)
    }

    func testSeekFoundLandsAndClearsMiss() {
        let store = demoStore()
        store.seek(messageID: "no-such-bubble")
        XCTAssertNotNil(store.jumpMissedID)
        store.seek(messageID: "rep-2")
        XCTAssertEqual(store.jumpTargetID, "rep-2")
        XCTAssertNil(store.jumpMissedID)
        XCTAssertEqual(store.seekAttempts, 2)
        XCTAssertEqual(store.seekLanded, 1)
        XCTAssertEqual(store.seekMissed, 1)
        // The session record survives the later land.
        XCTAssertEqual(store.lastMissedID, "no-such-bubble")
    }

    func testClearJumpMissedKeepsCounters() {
        let store = demoStore()
        store.seek(messageID: "no-such-bubble")
        store.clearJumpMissed()
        XCTAssertNil(store.jumpMissedID)
        XCTAssertEqual(store.seekAttempts, 1)
        XCTAssertEqual(store.seekMissed, 1)
        XCTAssertEqual(store.lastMissedID, "no-such-bubble")
    }

    func testCloseAndShowDemoClearArmedMiss() {
        let store = demoStore()
        store.seek(messageID: "no-such-bubble")
        store.close()
        XCTAssertNil(store.jumpMissedID)
        store.showDemo(
            chatID: DemoData.repliesID, chatName: "Replies",
            messages: DemoData.messages(for: DemoData.repliesID))
        XCTAssertNil(store.jumpMissedID)
        XCTAssertNil(store.jumpTargetID)
    }

    func testResetForAccountClearsMissRecord() {
        let store = demoStore()
        store.seek(messageID: "no-such-bubble")
        store.resetForAccount(displayName: "Me")
        XCTAssertNil(store.jumpMissedID)
        XCTAssertNil(store.lastMissedID)
    }

    // MARK: D6 (review-del2) — per-thread resets, busy seek, scoped pending seek

    /// D6: opening a new chat resets per-thread metadata — the name, the
    /// loaded flag, failed rows, the undo draft, the last forward — and a
    /// tombstone fade armed in the old chat never fires into the new one
    /// (same message id in both chats).
    func testOpenOnNewChatResetsThreadState() async {
        let store = demoStore()
        store.tombstoneFadeNanos = 50_000_000
        let first = store.messages[0]
        store.deleteMessage(id: first.id, isOneToOne: true)
        XCTAssertNotNil(store.deletedDraft, "delete arms the undo draft")
        store.forward(first, toChatID: "other")
        XCTAssertNotNil(store.lastForward, "forward arms last-forward state")
        store.noteSendFailed(id: "pending-z")
        let runner = FixedRunner([MessagesResponse(
            ok: true, chat_id: "b",
            messages: [ChatMessage(
                id: first.id, sender: "Pat", timestamp: "2020-01-01T00:00:00Z",
                content: "same id, other chat")],
            page_token: nil)])
        store.coreRunner = runner
        store.open(chatID: "b")
        XCTAssertNil(store.chatName, "stale name must not linger under the new id")
        XCTAssertFalse(store.didLoad, "cache miss starts unloaded on a new thread")
        XCTAssertTrue(store.failedIDs.isEmpty)
        XCTAssertNil(store.deletedDraft)
        XCTAssertNil(store.lastForward)
        XCTAssertNil(store.lastForwardDestName)
        try? await Task.sleep(nanoseconds: 300_000_000) // past the old chat's fade
        XCTAssertEqual(store.messages.map(\.id), [first.id], "the old fade must not fire into the new chat")
    }

    /// D6: a seek issued while a load is in flight records no verdict —
    /// busy is not a miss; the in-flight load may still bring the id.
    func testSeekWhileLoadingRecordsNoVerdict() async {
        let runner = FixedRunner([MessagesResponse(
            ok: true, chat_id: "c",
            messages: [ChatMessage(
                id: "m1", sender: "Pat", timestamp: "2020-01-01T00:00:00Z", content: "x"),
                ChatMessage(
                    id: "m9", sender: "Pat", timestamp: "2020-01-01T00:00:00Z", content: "y")],
            page_token: nil)])
        let s = ConversationStore()
        s.coreRunner = runner
        s.attachLiveForTesting(chatID: "c", messages: [], ownName: "Me")
        s.open(chatID: "c")
        XCTAssertTrue(s.loading)
        s.seek(messageID: "m9")
        XCTAssertNil(s.jumpMissedID, "busy must not arm a miss")
        XCTAssertEqual(s.seekAttempts, 0, "busy records no verdict")
        XCTAssertEqual(s.seekMissed, 0)
        let settled = await TestWait.until { !s.loading && s.messages.contains(where: { $0.id == "m9" }) }
        XCTAssertTrue(settled, "the in-flight load brings the id")
        XCTAssertNil(s.jumpMissedID)
        XCTAssertNil(s.jumpTargetID, "the skipped seek arms nothing")
    }

    /// D6: account switch drops the undo draft, forward state, fades and
    /// failed rows along with the paging state.
    func testResetForAccountClearsThreadState() {
        let store = demoStore()
        let first = store.messages[0]
        store.deleteMessage(id: first.id, isOneToOne: true)
        store.forward(first, toChatID: "other")
        store.noteSendFailed(id: "pending-z")
        store.resetForAccount(displayName: "Me")
        XCTAssertTrue(store.failedIDs.isEmpty)
        XCTAssertNil(store.deletedDraft)
        XCTAssertNil(store.lastForward)
        XCTAssertNil(store.lastForwardDestName)
        XCTAssertNil(store.chatID)
        XCTAssertNil(store.chatName)
    }

    /// D6: a pending message-hit seek is scoped to its target chat — a
    /// refused open keeps it (never leaks into the next selection), and
    /// only its own chat's open consumes it.
    func testPendingSeekStaysScopedToTargetChat() {
        let app = AppState(args: ["--demo"])
        app.blocked.block(chatID: "chat-A", name: "A")
        app.jumpToMessage(SearchHit(
            messageID: "m-x", chatID: "chat-A",
            sender: "", timestamp: "", preview: ""))
        // chat-A is blocked: the open refuses, and the seek stays armed.
        app.blocked.unblock(chatID: "chat-A")
        app.openChannel(channelID: "chat-B", channelName: "B")
        XCTAssertEqual(app.conv.chatID, "chat-B")
        XCTAssertNil(app.conv.jumpMissedID, "a seek for A must not miss in B")
        app.openChannel(channelID: "chat-A", channelName: "A")
        XCTAssertEqual(app.conv.chatID, "chat-A")
        XCTAssertEqual(app.conv.jumpMissedID, "m-x", "the seek fires in its own chat")
    }
}

/// D6: scripted newest-page/error feed (no gate, no network).
private final class FixedRunner: AccountCoreRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var pages: [MessagesResponse]

    init(_ pages: [MessagesResponse]) { self.pages = pages }

    private struct Fail: Error {}

    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        if T.self == String.self { return "Me" as! T }
        guard T.self == MessagesResponse.self else { throw Fail() }
        return lock.withLock {
            (pages.isEmpty
                ? MessagesResponse(ok: true, chat_id: "", messages: [], page_token: nil)
                : pages.removeFirst()) as! T
        }
    }
}
