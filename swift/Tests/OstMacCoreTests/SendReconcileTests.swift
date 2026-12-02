// SendReconcileTests — §106 (SENDFIX): the optimistic bubble always
// settles (POST answer / echo / verify), retries reuse the client
// message id (never a second server copy), and the open chat takes new
// messages from the live feed and the fallback poll cadence.
// Fake transport + fake clock only: no network, no user dirs.
import Foundation
import XCTest
@testable import OstMacCore

/// In-memory chat service: records every post, answers finds from what
/// "landed", and can lose answers / block posts.
private final class FakeService: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var posts: [OutgoingSend] = []
    private var landed: [String: ChatMessage] = [:] // cmid → server row
    /// Posts that throw a timeout; `landsAnyway` = the server kept it.
    var failPosts = 0
    var landsAnyway = false
    var nameIDs = true
    /// D4: when set, every verify read throws (unreadable page).
    var findError: Error?
    /// Verify reads served (D4: proves a retry re-verified).
    var findCalls: Int { lock.lock(); defer { lock.unlock() }; return _findCalls }
    private var _findCalls = 0
    var gate: DispatchSemaphore?
    private var next = 100

    func land(_ r: OutgoingSend) -> ChatMessage {
        if let row = landed[r.clientMessageID] { return row }
        next += 1
        let row = ChatMessage(id: "S\(next)", sender: "Owner", timestamp: "2026-09-28T18:20:06Z",
                              content: r.text, clientMessageID: r.clientMessageID)
        landed[r.clientMessageID] = row
        return row
    }

    var landedCount: Int { lock.lock(); defer { lock.unlock() }; return landed.count }
    var postCount: Int { lock.lock(); defer { lock.unlock() }; return posts.count }

    var transport: SendTransport {
        SendTransport(
            post: { [self] r in
                gate?.wait()
                lock.lock(); defer { lock.unlock() }
                posts.append(r)
                if failPosts > 0 {
                    failPosts -= 1
                    if landsAnyway { _ = land(r) }
                    throw URLError(.timedOut)
                }
                let row = land(r)
                return nameIDs ? row.id : nil
            },
            find: { [self] _, cmid in
                lock.lock(); defer { lock.unlock() }
                _findCalls += 1
                if let e = findError { throw e }
                return landed[cmid]
            })
    }
}

@MainActor
final class SendReconcileTests: XCTestCase {
    private func store(_ svc: FakeService) -> ConversationStore {
        let s = ConversationStore()
        s.attachLiveForTesting(chatID: "19:chat@thread.v2", ownName: "Owner")
        s.sendTransport = svc.transport
        return s
    }

    private func settle(_ s: ConversationStore, file: StaticString = #filePath, line: UInt = #line,
                        until done: @escaping () -> Bool) async {
        await TestWait.until { done() }
        XCTAssertTrue(done(), "did not settle", file: file, line: line)
    }

    func testStickerSendCarriesRefAndSettles() async {
        let svc = FakeService()
        let s = store(svc)
        s.sendSticker(pngPath: "/tmp/party.png", label: "Party")
        XCTAssertEqual(s.messages.count, 1)
        XCTAssertEqual(s.messages[0].content, "[Sticker: Party]")
        XCTAssertTrue(s.messages[0].id.hasPrefix("pending-"))
        await settle(s) { !s.messages[0].id.hasPrefix("pending-") }
        XCTAssertEqual(svc.posts.count, 1)
        XCTAssertEqual(svc.posts[0].sticker, StickerSendRef(pngPath: "/tmp/party.png", label: "Party"))
        XCTAssertTrue(s.failedIDs.isEmpty)
    }

    func testStickerBlankLabelDefaults() async {
        let svc = FakeService()
        let s = store(svc)
        s.sendSticker(pngPath: "/tmp/party.png", label: "   ")
        await settle(s) { !s.messages[0].id.hasPrefix("pending-") }
        XCTAssertEqual(s.messages[0].content, "[Sticker: Sticker]")
        XCTAssertEqual(svc.posts[0].sticker?.label, "Sticker")
        XCTAssertTrue(s.failedIDs.isEmpty)
    }

    func testPostAnswerSettlesBubbleWithServerID() async {
        let svc = FakeService()
        let s = store(svc)
        s.send(text: "test")
        XCTAssertEqual(s.messages.count, 1)
        XCTAssertTrue(s.messages[0].id.hasPrefix("pending-"))
        let cmid = s.messages[0].clientMessageID
        XCTAssertEqual(cmid?.count, 19)
        await settle(s) { !s.messages[0].id.hasPrefix("pending-") }
        XCTAssertEqual(s.messages.map(\.id), ["S101"])
        XCTAssertEqual(s.messages[0].clientMessageID, cmid)
        XCTAssertTrue(s.messages[0].isOwn)
        XCTAssertTrue(s.failedIDs.isEmpty)
        XCTAssertEqual(svc.postCount, 1)
    }

    func testEchoSettlesBubbleBeforeAnswerAndAnswerAddsNoDuplicate() async {
        let svc = FakeService()
        svc.gate = DispatchSemaphore(value: 0)
        let s = store(svc)
        s.send(text: "test")
        let local = s.messages[0]
        // Push echo (server id + same client id) lands while the POST hangs.
        s.ingest(realtime: RealtimeMessage(
            chatID: "19:chat@thread.v2", msgId: "S900", sender: "Owner", text: "test",
            time: "2026-09-28T18:20:06Z", isEdit: false, clientMessageID: local.clientMessageID))
        XCTAssertEqual(s.messages.map(\.id), ["S900"])
        XCTAssertFalse(s.messages[0].edited)
        XCTAssertTrue(s.messages[0].isOwn)
        svc.gate?.signal()
        await settle(s) { svc.postCount == 1 }
        try? await Task.sleep(nanoseconds: 50_000_000) // negative window: proves the late answer adds no row
        XCTAssertEqual(s.messages.count, 1, "answer after echo must not add a row")
        XCTAssertTrue(s.failedIDs.isEmpty)
    }

    func testTimeoutVerifiesAndSettlesWithoutRepost() async {
        let svc = FakeService()
        svc.failPosts = 1
        svc.landsAnyway = true // answer lost, message landed
        let s = store(svc)
        s.send(text: "test")
        await settle(s) { !s.messages[0].id.hasPrefix("pending-") }
        XCTAssertEqual(s.messages.map(\.id), ["S101"])
        XCTAssertTrue(s.failedIDs.isEmpty)
        XCTAssertEqual(svc.postCount, 1)
        XCTAssertEqual(svc.landedCount, 1)
    }

    func testTimeoutNotFoundFailsThenRetryReusesClientIDWithoutDuplicate() async {
        let svc = FakeService()
        svc.failPosts = 1 // timed out and did NOT land
        let s = store(svc)
        s.send(text: "test")
        let localID = s.messages[0].id
        await settle(s) { s.failedIDs.contains(localID) }
        XCTAssertEqual(s.messages.map(\.id), [localID], "failed row stays, one row")
        XCTAssertEqual(s.retry(id: localID), "test")
        await settle(s) { !s.messages[0].id.hasPrefix("pending-") }
        XCTAssertEqual(svc.postCount, 2)
        XCTAssertEqual(Set(svc.posts.map(\.clientMessageID)).count, 1, "retry reuses the client id")
        XCTAssertEqual(svc.landedCount, 1, "one server message")
        XCTAssertEqual(s.messages.count, 1)
        XCTAssertTrue(s.failedIDs.isEmpty)
    }

    func testRetryAfterLateLandingSettlesWithoutSecondPost() async {
        let svc = FakeService()
        svc.failPosts = 1
        let s = store(svc)
        s.send(text: "test")
        let localID = s.messages[0].id
        await settle(s) { s.failedIDs.contains(localID) }
        // The first post shows up on the server after the verify read.
        _ = svc.land(svc.posts[0])
        s.retry(id: localID)
        await settle(s) { !s.messages[0].id.hasPrefix("pending-") }
        XCTAssertEqual(svc.postCount, 1, "verify-first retry never re-posts a landed send")
        XCTAssertEqual(s.messages.count, 1)
    }

    func testUnnamedAnswerSettlesViaReadBack() async {
        let svc = FakeService()
        svc.nameIDs = false
        let s = store(svc)
        s.send(text: "test")
        await settle(s) { !s.messages[0].id.hasPrefix("pending-") }
        XCTAssertEqual(s.messages.map(\.id), ["S101"])
    }

    func testIncomingMessageInOpenChatAppendsOnce() {
        let s = ConversationStore()
        s.attachLiveForTesting(
            chatID: "19:chat@thread.v2",
            messages: [ChatMessage(id: "1", sender: "Owner", timestamp: "t1", content: "hi", isOwn: true)],
            ownName: "Owner")
        let reply = RealtimeMessage(
            chatID: "19:chat@thread.v2", msgId: "2", sender: "Alice Smith", text: "reply",
            time: "t2", isEdit: false, clientMessageID: "777")
        s.ingest(realtime: reply)
        s.ingest(realtime: reply) // redelivery (push + poll) = same row
        XCTAssertEqual(s.messages.map(\.id), ["1", "2"])
        XCTAssertFalse(s.messages[1].isOwn)
        XCTAssertFalse(s.messages[1].edited)
    }

    func testPageMergeSettlesLocalRowsByClientIDAndKeepsUnseenConfirmed() {
        let old = ChatMessage(id: "1", sender: "A", timestamp: "t1", content: "a")
        let pending = ChatMessage(id: "pending-5", sender: "Me", timestamp: "t2", content: "x",
                                  isOwn: true, clientMessageID: "5")
        let confirmed = ChatMessage(id: "S7", sender: "Owner", timestamp: "t3", content: "y",
                                    isOwn: true, clientMessageID: "7")
        let list = [old, pending, confirmed]
        // Page carries the pending send (by client id) but predates S7.
        let page = [old, ChatMessage(id: "S5", sender: "Owner", timestamp: "t2", content: "x",
                                     clientMessageID: "5")]
        let merged = ConversationStore.mergedNewest(page, into: list, keeping: ["S7"])
        XCTAssertEqual(merged.map(\.id), ["1", "S5", "S7"])
        // Without the unseen hold the stale page would drop the new send.
        XCTAssertEqual(ConversationStore.mergedNewest(page, into: list).map(\.id), ["1", "S5"])
    }

    func testPollCadenceIsFastAfterActivityAndStopsWhenHidden() {
        var t = Date(timeIntervalSince1970: 1_000)
        let poller = OpenChatPoller(now: { t })
        XCTAssertFalse(poller.shouldPoll(chatOpen: false, visible: true, busy: false))
        XCTAssertTrue(poller.shouldPoll(chatOpen: true, visible: true, busy: false))
        t += 1
        XCTAssertFalse(poller.shouldPoll(chatOpen: true, visible: true, busy: false))
        t += 1 // 2s: hot cadence
        XCTAssertTrue(poller.shouldPoll(chatOpen: true, visible: true, busy: false))
        t += 2
        XCTAssertFalse(poller.shouldPoll(chatOpen: true, visible: false, busy: false), "hidden = no poll")
        XCTAssertFalse(poller.shouldPoll(chatOpen: true, visible: true, busy: true), "never over a load")
        t += 100 // quiet 104s → warm (5s)
        XCTAssertTrue(poller.shouldPoll(chatOpen: true, visible: true, busy: false))
        t += 3
        XCTAssertFalse(poller.shouldPoll(chatOpen: true, visible: true, busy: false))
        poller.noteActivity(pollNow: true) // focus / arrival
        XCTAssertTrue(poller.shouldPoll(chatOpen: true, visible: true, busy: false))
        t += 400 // quiet 400s → idle cadence (15s)
        XCTAssertTrue(poller.shouldPoll(chatOpen: true, visible: true, busy: false))
        t += 10
        XCTAssertFalse(poller.shouldPoll(chatOpen: true, visible: true, busy: false))
        t += 5
        XCTAssertTrue(poller.shouldPoll(chatOpen: true, visible: true, busy: false))
    }

    /// File send (§106): a failed attempt keeps the row's client message
    /// id; Retry re-sends with the SAME id and verifies first (a file
    /// message that landed is never posted twice).
    @MainActor
    func testFileSendRetryReusesClientIDAndVerifiesFirst() async {
        let calls = LockedBox<[(String, Bool)]>([])
        let store = ComposeAttachmentsStore(
            uploadIdem: { _, path, cmid, verifyFirst in
                calls.mutate { $0.append((cmid, verifyFirst)) }
                if calls.value.count == 1 { throw URLError(.timedOut) }
                return SharedFileUploadResponse(ok: true, file: SharedFile(id: "f", name: path, size: 1))
            },
            sizeProbe: { _ in 10 })
        store.stage(paths: ["/x/a.pdf"])
        _ = await store.uploadPending(chatID: "19:a_b@unq.gbl.spaces")
        guard let row = store.attachments.first, case .failed = row.state else {
            return XCTFail("first attempt must fail")
        }
        store.retry(id: row.id)
        let done = await store.uploadPending(chatID: "19:a_b@unq.gbl.spaces")
        XCTAssertEqual(done.count, 1)
        let c = calls.value
        XCTAssertEqual(c.count, 2)
        XCTAssertEqual(c[0].0, c[1].0, "retry reuses the client message id")
        XCTAssertEqual(c[0].0.count, 19)
        XCTAssertFalse(c[0].1)
        XCTAssertTrue(c[1].1, "retry verifies first")
    }

    /// D4: a failed verify read is not proof of absence — a timed-out
    /// post plus an unreadable page must report unknown, never failed.
    func testPostErrorWithFailingVerifyIsUnknownNotFailed() {
        let t = SendTransport(
            post: { _ in throw URLError(.timedOut) },
            find: { _, _ in throw URLError(.networkConnectionLost) })
        let outcome = SendPipeline.run(
            OutgoingSend(chatID: "c", text: "x", clientMessageID: "k1"), transport: t)
        switch outcome {
        case .failed:
            XCTFail("a failed verify read must not count as absence")
        default:
            break
        }
    }

    /// D4: the kept distinction — a readable page without the row still
    /// reports a genuine absence as failed.
    func testPostErrorWithMissStaysFailed() {
        let t = SendTransport(
            post: { _ in throw URLError(.timedOut) },
            find: { _, _ in nil })
        let outcome = SendPipeline.run(
            OutgoingSend(chatID: "c", text: "x", clientMessageID: "k1"), transport: t)
        guard case .failed = outcome else {
            return XCTFail("a verified miss must stay failed, got \(outcome)")
        }
    }

    /// D4: a retry whose verify read fails must not re-post blindly (a
    /// duplicate post) and must not claim a verified absence either.
    func testVerifyFirstWithFailingVerifyNeverReposts() {
        var posts = 0
        let t = SendTransport(
            post: { _ in posts += 1; return "S1" },
            find: { _, _ in throw URLError(.networkConnectionLost) })
        let outcome = SendPipeline.run(
            OutgoingSend(chatID: "c", text: "x", clientMessageID: "k1"),
            transport: t, verifyFirst: true)
        XCTAssertEqual(posts, 0, "unknown verify must not re-post")
        if case .failed = outcome {
            XCTFail("unknown verify must not count as absence")
        }
    }

    /// D4: the logical (idempotency) key is stable end-to-end — a caller
    /// retry passes the receipt's key back instead of minting a fresh one
    /// per invocation, so the server dedupes by key (no second copy).
    func testPostVerifiedKeepsCallerKeyEndToEnd() throws {
        var keys: [String] = []
        let t = SendTransport(
            post: { r in keys.append(r.clientMessageID); return "S1" },
            find: { _, _ in nil })
        let first = try SendPipeline.postVerified(chatID: "c", text: "hi", transport: t)
        XCTAssertEqual(first.serverID, "S1")
        XCTAssertEqual(first.clientMessageID.count, 19)
        XCTAssertEqual(keys, [first.clientMessageID])
        let second = try SendPipeline.postVerified(
            chatID: "c", text: "hi", clientMessageID: first.clientMessageID, transport: t)
        XCTAssertEqual(second.clientMessageID, first.clientMessageID)
        XCTAssertEqual(keys, [first.clientMessageID, first.clientMessageID])
    }

    /// D4: postVerified surfaces a failed read as unknown (carrying the
    /// key for reconcile/retry), not as a verified absence.
    func testPostVerifiedUnknownCarriesKey() {
        let t = SendTransport(
            post: { _ in throw URLError(.timedOut) },
            find: { _, _ in throw URLError(.networkConnectionLost) })
        do {
            _ = try SendPipeline.postVerified(chatID: "c", text: "x", transport: t)
            XCTFail("must throw on unknown")
        } catch let CoreCallError.unknown(_, cmid) {
            XCTAssertEqual(cmid.count, 19)
        } catch {
            XCTFail("must throw unknown, got \(error)")
        }
    }

    /// D4 (store): an unreadable verify page marks the bubble failed with
    /// the unknown state (Retry stays), and the retry re-verifies first —
    /// no second post while the read is down; it settles without a second
    /// post once the read recovers onto the landed row.
    @MainActor
    func testUnknownVerifyMarksBubbleAndRetryReverifies() async {
        let svc = FakeService()
        svc.failPosts = 1 // timed out and did NOT land
        svc.findError = URLError(.networkConnectionLost)
        let s = store(svc)
        s.send(text: "test")
        let localID = s.messages[0].id
        await settle(s) { s.failedIDs.contains(localID) }
        XCTAssertTrue(s.error?.contains("status unknown") ?? false, "got: \(s.error ?? "nil")")
        XCTAssertEqual(svc.postCount, 1)
        // Retry while the read is still down: verify-first, no re-post.
        let finds = svc.findCalls
        XCTAssertEqual(finds, 1, "first attempt verified once")
        s.retry(id: localID)
        await settle(s) { svc.findCalls > finds }
        XCTAssertEqual(svc.postCount, 1, "unknown verify must not re-post")
        XCTAssertTrue(s.failedIDs.contains(localID))
        // The first post lands late and the read recovers: the retry
        // settles via verify with no second post.
        svc.findError = nil
        _ = svc.land(svc.posts[0])
        s.retry(id: localID)
        await settle(s) { !s.messages[0].id.hasPrefix("pending-") }
        XCTAssertEqual(svc.postCount, 1)
        XCTAssertEqual(svc.landedCount, 1)
        XCTAssertTrue(s.failedIDs.isEmpty)
    }

    /// Retry with a passed-back key verifies first on that same key (a
    /// lost answer never becomes a blind second post). First attempts
    /// (fresh key) post without a pre-read.
    func testPostVerifiedRetryKeyVerifiesFirst() throws {
        var posts = 0
        var finds = 0
        let t = SendTransport(
            post: { r in posts += 1; return "S1" },
            find: { _, cmid in finds += 1
                return ChatMessage(id: "S1", sender: "O", timestamp: "t",
                                   content: "x", clientMessageID: cmid) })
        let first = try SendPipeline.postVerified(chatID: "c", text: "hi", transport: t)
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(finds, 0, "first attempt posts without a pre-read")
        let second = try SendPipeline.postVerified(
            chatID: "c", text: "hi", clientMessageID: first.clientMessageID, transport: t)
        XCTAssertEqual(second.serverID, "S1")
        XCTAssertEqual(posts, 1, "retry verifies first: no second post")
        XCTAssertEqual(finds, 1)
    }

    /// Response invariant: a verify read-back carrying another send's
    /// key settles nothing — ambiguous delivery reports unknown, never
    /// failed and never settled on a foreign row.
    func testVerifyRejectsForeignRowAsUnknown() {
        let t = SendTransport(
            post: { _ in throw URLError(.timedOut) },
            find: { _, _ in ChatMessage(id: "S9", sender: "O", timestamp: "t",
                                        content: "other", clientMessageID: "someone-else") })
        let outcome = SendPipeline.run(
            OutgoingSend(chatID: "c", text: "x", clientMessageID: "k1"), transport: t)
        guard case .unknown = outcome else {
            return XCTFail("a foreign verify row must not settle, got \(outcome)")
        }
    }

    /// Response invariant: an empty POST answer id names nothing — the
    /// attempt settles via read-back, not as a named server id.
    func testEmptyPostIDSettlesUnnamed() {
        var finds = 0
        let t = SendTransport(
            post: { _ in "" },
            find: { _, cmid in finds += 1
                return ChatMessage(id: "S1", sender: "O", timestamp: "t",
                                   content: "x", clientMessageID: cmid) })
        let outcome = SendPipeline.run(
            OutgoingSend(chatID: "c", text: "x", clientMessageID: "k1"), transport: t)
        guard case .sent(let id, _, _) = outcome else {
            return XCTFail("must stay sent, got \(outcome)")
        }
        XCTAssertEqual(id, "S1", "empty answer id must not name the send")
        XCTAssertEqual(finds, 1)
    }

    /// Echo ownership agreement: a peer row met by a peer echo is not
    /// our send — it upserts normally instead of settling into (and
    /// being promoted to) our bubble.
    func testPeerEchoDoesNotSettlePeerRow() {
        let peer = ChatMessage(id: "p1", sender: "Alice Smith", timestamp: "t1",
                               content: "hi", clientMessageID: "k9")
        let s = ConversationStore()
        s.attachLiveForTesting(chatID: "c", messages: [peer], ownName: "Owner")
        XCTAssertFalse(s.messages[0].isOwn)
        s.ingest(realtime: RealtimeMessage(
            chatID: "c", msgId: "S9", sender: "Alice Smith", text: "hi",
            time: "t2", isEdit: false, clientMessageID: "k9"))
        XCTAssertEqual(s.messages.count, 2, "peer echo must upsert, not settle")
        XCTAssertFalse(s.messages[0].isOwn)
        XCTAssertEqual(s.messages[0].id, "p1")
    }

    /// A live push that lands while a poll GET is in flight: the stale
    /// page (served before the push) must not drop the pushed row.
    func testStalePageKeepsRowPushedAfterIt() {
        let a = ChatMessage(id: "1000", sender: "A", timestamp: "t1", content: "x")
        let b = ChatMessage(id: "2000", sender: "B", timestamp: "t2", content: "y")
        let pushed = ChatMessage(id: "3000", sender: "B", timestamp: "t3", content: "z")
        let merged = ConversationStore.mergedNewest([a, b], into: [a, b, pushed])
        XCTAssertEqual(merged.map(\.id), ["1000", "2000", "3000"])
        // A row inside the page window that the page no longer carries
        // (deleted server-side) still goes.
        let gone = ConversationStore.mergedNewest([a, pushed], into: [a, b, pushed])
        XCTAssertEqual(gone.map(\.id), ["1000", "3000"])
    }
}
