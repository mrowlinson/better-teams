// MsgS2bRegressionTests.swift — msg-s2b lane (§2 High rows 5-8).
// Synthetic fixtures only; never the network, accounts, or keychain.
import XCTest

@testable import OstMacCore

@MainActor
final class MsgS2bRegressionTests: XCTestCase {
    /// Demo AppState (mirrors ExternChatTests process-global hygiene).
    func demoApp() -> AppState {
        RichMediaCache.memoryOnly = true
        return AppState(args: ["--demo"])
    }

    func priya() -> TeamMember {
        TeamMember(id: "u-priya", displayName: "Priya Nair", userId: "oid-priya", email: "priya@example.com")
    }

    // MARK: - F1: awaited exact-ID 1:1 resolve

    func testResolveOneToOneReturnsExactDemoID() async {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        let id = await app.resolveOneToOneChatID(for: priya())
        XCTAssertEqual(id, PersonChat.demoChatID(for: priya()))
    }

    func testResolveOneToOneNoRefReportsInsteadOfPasting() async {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        let nobody = TeamMember(id: "u-x", displayName: "Nobody")
        let noRef = await app.resolveOneToOneChatID(for: nobody)
        XCTAssertNil(noRef)
        XCTAssertEqual(app.newChatError, "No one to add.")
    }

    func testOpenNewChatReturnsOpenedIDNotStaleOpenChatID() async {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        app.openChatID = "stale-chat"
        let id = await app.openNewChat(people: [priya()], topic: nil)
        XCTAssertEqual(id, PersonChat.demoChatID(for: priya()))
        XCTAssertEqual(app.openChatID, PersonChat.demoChatID(for: priya()))
    }

    func testOpenSearchPersonJumpsToResolvedID() async throws {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        app.openChatID = "stale-chat"
        app.openSearchPerson(priya())
        let expected = PersonChat.demoChatID(for: priya())
        var landed: String? = "stale-chat"
        for _ in 0 ..< 200 {
            landed = app.openChatID
            if landed == expected { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(landed, expected)
    }

    // MARK: - F2: restore-if-unsuperseded

    func testRestoreClearedReadRowRestoresBothStoresWhenUntouched() {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        app.unread.ingestBackground(["c1": 2])
        app.mentions.adopt(["c1"])
        let prior = app.unread.snapshot(chatID: "c1")
        app.unread.markRead(chatID: "c1")
        app.mentions.markRead(chatID: "c1")
        app.restoreClearedReadRow("c1", unreadPrior: prior, mentionFlagged: true)
        XCTAssertTrue(app.unread.isUnread(chatID: "c1"))
        XCTAssertTrue(app.mentions.contains(chatID: "c1"))
    }

    func testRestoreClearedReadRowKeepsNewerPushBadge() {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        app.unread.ingestBackground(["c1": 2])
        app.mentions.adopt(["c1"])
        let prior = app.unread.snapshot(chatID: "c1")
        app.unread.markRead(chatID: "c1")
        app.mentions.markRead(chatID: "c1")
        // A newer push supersedes the batch clear: restore must not drop it.
        app.unread.ingestBackground(["c1": 5])
        app.restoreClearedReadRow("c1", unreadPrior: prior, mentionFlagged: true)
        XCTAssertEqual(app.unread.count(for: "c1"), 5)
    }

    func testRestoreClearedReadRowSkipsMentionWhenChatOpen() {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        app.unread.ingestBackground(["c1": 2])
        app.mentions.adopt(["c1"])
        let prior = app.unread.snapshot(chatID: "c1")
        app.unread.markRead(chatID: "c1")
        app.mentions.markRead(chatID: "c1")
        app.openChatID = "c1" // user is looking at it: no re-flag
        app.restoreClearedReadRow("c1", unreadPrior: prior, mentionFlagged: true)
        XCTAssertFalse(app.mentions.contains(chatID: "c1"))
    }

    // MARK: - F3: serialized background sweeps

    nonisolated func bgAccounts() -> [AccountRecord] {
        [
            AccountRecord(id: "acct-a", displayName: "Amy Active", userID: "oid-a"),
            AccountRecord(id: "acct-b", displayName: "Beth Away", userID: "oid-b"),
        ]
    }

    nonisolated func bgChat(id: String = "19:g@thread.v2", fp: String = "t1") -> ChatItem {
        ChatItem(
            chatId: id, name: "Grp", is_group: true,
            last_message_time: fp, last_message_sender: "Ava",
            last_message_preview: "hi")
    }

    /// Per-call fetch gate: call 1 (seed) returns immediately; later
    /// calls block until released. A shared semaphore alone cannot gate
    /// this — the seed fetch would trip it before the sweep under test
    /// even starts (that deadlock killed the first draft of this test).
    final class GatedFetch: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        func next() -> Int {
            lock.lock(); defer { lock.unlock() }
            calls += 1
            return calls
        }
    }

    func testOverlappingSweepCoalescesInsteadOfDoubleEmitting() {
        let gate = GatedFetch()
        let poller = BackgroundAccountPoller(fetch: { _ in
            if gate.next() == 1 {
                return ChatsResponse(ok: true, chats: [self.bgChat(fp: "t1")])
            }
            gate.entered.signal()
            gate.release.wait()
            return ChatsResponse(ok: true, chats: [self.bgChat(fp: "t2")])
        })
        // Seed the snapshot, then change the row so the next sweep emits.
        _ = poller.pollOnce(accounts: bgAccounts(), activeID: "acct-a")
        let done = DispatchSemaphore(value: 0)
        var first: [BackgroundChatEvent] = []
        DispatchQueue.global().async {
            first = poller.pollOnce(accounts: self.bgAccounts(), activeID: "acct-a")
            done.signal()
        }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 30), .success)
        // Overlapping sweep for the same account coalesces: no second fetch.
        XCTAssertTrue(poller.pollOnce(accounts: bgAccounts(), activeID: "acct-a").isEmpty)
        gate.release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(first.count, 1)
    }

    func testDropDuringFlightDiscardsLateSnapshot() {
        let gate = GatedFetch()
        let poller = BackgroundAccountPoller(fetch: { _ in
            if gate.next() == 1 {
                return ChatsResponse(ok: true, chats: [self.bgChat(fp: "t1")])
            }
            gate.entered.signal()
            gate.release.wait()
            return ChatsResponse(ok: true, chats: [self.bgChat(fp: "t2")])
        })
        _ = poller.pollOnce(accounts: bgAccounts(), activeID: "acct-a")
        XCTAssertEqual(poller.snapshotAccountIDs.sorted(), ["acct-b"])
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = poller.pollOnce(accounts: self.bgAccounts(), activeID: "acct-a")
            done.signal()
        }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 30), .success)
        poller.drop(accountID: "acct-b")
        gate.release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 30), .success)
        XCTAssertTrue(poller.snapshotAccountIDs.isEmpty)
    }

    // MARK: - F4: coordinator verify + server-backed mark-read

    func testOpenFromNotificationOpensExactChatForActiveAccount() async {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        // Nil account rides the active account; the jump fallback opens
        // the exact banner chat (no section driving headless).
        let opened = await app.openFromNotification(chatID: "c1", accountID: nil)
        XCTAssertTrue(opened)
        XCTAssertEqual(app.openChatID, "c1")
    }

    func testSwitchAccountRejectsUnknownAccount() async {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        // The coordinator's verify step: an unknown banner account never
        // switches (the coordinator drops it loud instead of opening in
        // the wrong account — the note itself needs an app host, so it
        // is not asserted headless).
        let switched = await app.switchAccount(to: "no-such-account")
        XCTAssertFalse(switched)
        XCTAssertNil(app.openChatID)
    }

    func testMarkReadFromNotificationRejectsUnknownChatWithoutAccount() async {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        app.unread.ingestBackground(["c1": 2])
        app.mentions.adopt(["c1"])
        let ok = await app.markReadFromNotification(chatID: "no-such-chat", accountID: nil)
        XCTAssertFalse(ok)
        // Rejected, never blind-marked: both stores untouched.
        XCTAssertTrue(app.unread.isUnread(chatID: "c1"))
        XCTAssertTrue(app.mentions.contains(chatID: "c1"))
    }

    func testMarkReadFromNotificationRejectsForeignAccountInDemo() async {
        let app = demoApp()
        defer { RichMediaCache.memoryOnly = false }
        app.unread.ingestBackground(["c1": 2])
        let ok = await app.markReadFromNotification(chatID: "c1", accountID: "acct-b")
        XCTAssertFalse(ok)
        XCTAssertTrue(app.unread.isUnread(chatID: "c1"))
    }
}
