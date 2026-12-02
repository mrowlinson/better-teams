// MsgP3aTests.swift — lane msg-p3a (message.md Part 2 §3, High rows 1-3):
// stable sender identity + verified privileged ops (H1), delta-only
// arrival journal with finalize on every terminal path (H2), and typed
// delete/reaction replay with EFFECTIVE rows to persistence+search (H3).
// Behavior runs through stable store APIs; pure helpers are covered
// directly. Synthetic fixtures only.
import Foundation
import XCTest

@testable import OstMacCore

/// Scripted runner: whoami answers as Owner/oid-1; messages/messagePage
/// calls pop scripted pages; every other call parks on `gate` then throws
/// (stands in for a slow failing server without network).
private final class P3aRunner: AccountCoreRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var pages: [Result<MessagesResponse, Error>]
    private var calls = 0
    let gate = DispatchSemaphore(value: 0)
    struct Fail: Error {}

    init(_ pages: [Result<MessagesResponse, Error>] = []) {
        self.pages = pages
    }

    var pageCalls: Int { lock.withLock { calls } }

    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        if T.self == WhoamiResponse.self {
            return WhoamiResponse(ok: true, id: "oid-1", display_name: "Owner", mail: nil) as! T
        }
        if T.self == MessagesResponse.self {
            let next: Result<MessagesResponse, Error> = lock.withLock {
                calls += 1
                return pages.isEmpty
                    ? .success(MessagesResponse(ok: true, chat_id: "c", messages: [], page_token: nil))
                    : pages.removeFirst()
            }
            return try next.get() as! T
        }
        gate.wait()
        throw Fail()
    }
}

/// Runner whose first messages call parks on `gate` (the test injects
/// live events mid-flight, then releases); later calls pop `pages`.
private final class P3aGateRunner: AccountCoreRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var pages: [MessagesResponse] = []
    let gate = DispatchSemaphore(value: 0)

    var messageCalls: Int { lock.withLock { calls } }
    struct GateFail: Error {}

    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        if T.self == WhoamiResponse.self {
            return WhoamiResponse(ok: true, id: "oid-1", display_name: "Owner", mail: nil) as! T
        }
        if T.self == MessagesResponse.self {
            let n = lock.withLock { calls += 1; return calls }
            if n == 1 { gate.wait() }
            let p = lock.withLock { pages.isEmpty
                ? MessagesResponse(ok: true, chat_id: "c", messages: [], page_token: nil)
                : pages.removeFirst() }
            return p as! T
        }
        throw GateFail()
    }
}

private func p3aMsg(
    _ id: String, _ content: String = "x", sender: String = "Pat",
    senderID: String? = nil, reactions: [ReactionCount] = []
) -> ChatMessage {
    ChatMessage(
        id: id, sender: sender, timestamp: "2020-01-01T00:00:00Z",
        content: content, reactions: reactions, senderID: senderID)
}

private func p3aPage(_ rows: [ChatMessage], token: String? = nil) -> MessagesResponse {
    MessagesResponse(ok: true, chat_id: "c", messages: rows, page_token: token)
}

@MainActor
final class MsgP3aTests: XCTestCase {
    private func settle(_ s: ConversationStore, _ extra: (() -> Bool)? = nil) async {
        let ok = await TestWait.until(interval: 0.005) {
            !s.loading && !s.refreshing && !s.loadingMore && (extra?() ?? true)
        }
        if !ok { XCTFail("store never settled") }
    }

    // MARK: - H1 ownership / senderID / mriIsSelf

    func testAsChatMessageCarriesSenderID() {
        let ev = RealtimeMessage(
            chatID: "c", msgId: "m1", sender: "Owner",
            senderID: "8:orgid:oid-1", text: "hi", time: "t",
            isEdit: false)
        XCTAssertEqual(ev.asChatMessage.senderID, "8:orgid:oid-1")
    }

    func testResolveIsOwnPrefersStableIDOverName() {
        // Same-named foreign row reads peer even though the name matches.
        XCTAssertFalse(ConversationStore.resolveIsOwn(
            sender: "Owner", senderID: "8:orgid:oid-9",
            ownName: "Owner", ownID: "8:orgid:oid-1"))
        // Drifted/renamed own row with a matching id stays own.
        XCTAssertTrue(ConversationStore.resolveIsOwn(
            sender: "Old Name", senderID: "8:orgid:oid-1",
            ownName: "New Name", ownID: "oid-1"))
        // Identity-less payloads keep the cosmetic name match.
        XCTAssertTrue(ConversationStore.resolveIsOwn(
            sender: "Owner", senderID: nil, ownName: "Owner", ownID: nil))
        XCTAssertFalse(ConversationStore.resolveIsOwn(
            sender: "Owner", senderID: nil, ownName: "", ownID: nil))
    }

    func testSameNamedForeignRowDeniedEditAndDelete() {
        let s = ConversationStore()
        let row = p3aMsg("m1", "keep", sender: "Owner", senderID: "8:orgid:oid-9")
        // Attach with the colliding display name as the signed-in owner.
        s.attachLiveForTesting(chatID: "c", messages: [row], ownName: "Owner", ownID: "8:orgid:oid-1")
        XCTAssertFalse(s.messages[0].isOwn, "foreign stable id beats the name match")
        s.edit(messageID: "m1", text: "hacked")
        XCTAssertEqual(s.messages[0].content, "keep", "edit refused without a verified principal")
        s.deleteMessage(id: "m1")
        XCTAssertFalse(s.messages[0].deleted, "delete refused without a verified principal")
        XCTAssertTrue(s.messages.contains(where: { $0.id == "m1" }))
    }

    func testRestampKeepsOwnRowAcrossNameDrift() {
        let s = ConversationStore()
        let row = p3aMsg("m1", "mine", sender: "Old Name", senderID: "8:orgid:oid-1")
        s.attachLiveForTesting(chatID: "c", messages: [row], ownName: "Old Name", ownID: "8:orgid:oid-1")
        XCTAssertTrue(s.messages[0].isOwn)
        s.adoptIdentity(displayName: "New Married Name", userID: "8:orgid:oid-1")
        XCTAssertTrue(s.messages[0].isOwn, "stable id survives the rename")
    }

    func testMriIsSelfUsesParsedPrincipalEquality() {
        XCTAssertTrue(CoreReads.mriIsSelf("8:orgid:oid-1", selfOID: "oid-1"))
        XCTAssertTrue(CoreReads.mriIsSelf("8:orgid:OID-1", selfOID: "oid-1"))
        XCTAssertTrue(CoreReads.mriIsSelf("8:orgid:oid-1", selfOID: "8:orgid:oid-1"))
        // A short id that merely ends the MRI is not self.
        XCTAssertFalse(CoreReads.mriIsSelf("8:orgid:oid-1", selfOID: "id-1"))
        XCTAssertFalse(CoreReads.mriIsSelf("8:orgid:oid-1", selfOID: "oid-2"))
        XCTAssertFalse(CoreReads.mriIsSelf("", selfOID: "oid-1"))
        XCTAssertFalse(CoreReads.mriIsSelf("8:orgid:oid-1", selfOID: ""))
    }

    func testStoredSnapshotRoundTripsSenderID() throws {
        let row = p3aMsg("m1", "hi", sender: "Owner", senderID: "8:orgid:oid-1")
        let data = try ChatSnapshot.encode([row])
        let back = try ChatSnapshot.decode(data)
        XCTAssertEqual(back.first?.senderID, "8:orgid:oid-1")
        // Legacy wire lines without sender_id still load as identity-less.
        let legacy = #"{"id":"m0","sender":"Pat","timestamp":"t","content":"x"}"#.data(using: .utf8)!
        XCTAssertNil(try ChatSnapshot.decodeLine(legacy).senderID)
    }

    // MARK: - H2 delta-only journal

    func testNamelessReloadDoesNotUndoServerEdit() async {
        let runner = P3aRunner([.success(p3aPage([p3aMsg("m1", "edited")]))])
        let s = ConversationStore()
        s.coreRunner = runner
        s.historyCache = .memoryOnly()
        s.attachLiveForTesting(chatID: "c", messages: [p3aMsg("m1", "old")], ownName: "Owner")
        s.open(chatID: "c", chatName: nil)
        await settle(s)
        XCTAssertEqual(s.messages.map(\.id), ["m1"])
        XCTAssertEqual(s.messages.first?.content, "edited", "fresh page wins over the stale baseline")
    }

    func testNamedAndNamelessReloadsAgree() async {
        let page = p3aPage([p3aMsg("m1", "edited")])
        let seed = [p3aMsg("m1", "old"), p3aMsg("m2", "gone")]
        let nameless = ConversationStore()
        nameless.coreRunner = P3aRunner([.success(page)])
        nameless.historyCache = .memoryOnly()
        nameless.attachLiveForTesting(chatID: "c", messages: seed, ownName: "Owner")
        nameless.open(chatID: "c", chatName: nil)
        await settle(nameless)
        let named = ConversationStore()
        named.coreRunner = P3aRunner([.success(page)])
        named.historyCache = .memoryOnly()
        named.attachLiveForTesting(chatID: "c", messages: seed, ownName: "Owner")
        named.open(chatID: "c", chatName: "C")
        await settle(named)
        XCTAssertEqual(nameless.messages.map(\.id), ["m1"])
        XCTAssertEqual(named.messages.map(\.id), nameless.messages.map(\.id))
        XCTAssertEqual(named.messages.first?.content, "edited")
    }

    func testFailedFirstPageFinalizesJournal() async {
        struct Boom: Error {}
        let page = p3aPage([p3aMsg("m1", "new"), p3aMsg("m9", "new")])
        let runner = P3aRunner([.failure(Boom()), .success(page)])
        let s = ConversationStore()
        s.coreRunner = runner
        s.historyCache = .memoryOnly()
        s.attachLiveForTesting(chatID: "c", messages: [p3aMsg("m1", "old")], ownName: "Owner")
        s.open(chatID: "c", chatName: nil)
        await settle(s)
        // Same-chat opens persist-then-load, so they take the cached
        // path: a first-page failure surfaces as a quiet refresh notice.
        XCTAssertNotNil(s.refreshError, "first page failed")
        XCTAssertNil(s.error)
        // A text-only edit observed while the failed open was terminally
        // closed must not linger into the retry's merge.
        s.ingestEdited(id: "m9", content: "stale")
        s.retryOpen()
        await settle(s) { s.messages.count == 2 }
        XCTAssertNil(s.error)
        XCTAssertEqual(s.messages.first(where: { $0.id == "m9" })?.content, "new")
        XCTAssertEqual(s.messages.first(where: { $0.id == "m1" })?.content, "new")
    }

    // MARK: - H3 typed replay, refresh, EFFECTIVE rows

    func testDeleteDuringOpenReplayedOverPage() async {
        let runner = P3aGateRunner()
        runner.pages = [p3aPage([p3aMsg("m1", "alive")])]
        let s = ConversationStore()
        s.coreRunner = runner
        s.historyCache = .memoryOnly()
        s.attachLiveForTesting(chatID: "c", messages: [], ownName: "Owner")
        s.open(chatID: "c", chatName: nil)
        s.ingestDeleted(id: "m1")
        runner.gate.signal()
        await settle(s)
        XCTAssertFalse(s.messages.contains(where: { $0.id == "m1" }),
                       "live delete beats the page that still carries the row")
    }

    func testReactionPatchDuringOpenSurvivesPage() async {
        let heart = [ReactionCount(emoji: "❤️", count: 1)]
        let runner = P3aGateRunner()
        // The page predates the live patch (and still carries a stale
        // heart the peer then cleared): replay applies both verbatim.
        runner.pages = [p3aPage([
            p3aMsg("m1", "a", reactions: heart),
            p3aMsg("m2", "b"),
        ])]
        let s = ConversationStore()
        s.coreRunner = runner
        s.historyCache = .memoryOnly()
        s.attachLiveForTesting(chatID: "c", messages: [], ownName: "Owner")
        s.open(chatID: "c", chatName: nil)
        s.applyReactions(id: "m1", reactions: [])
        s.applyReactions(id: "m2", reactions: heart)
        runner.gate.signal()
        await settle(s)
        XCTAssertEqual(s.messages.first(where: { $0.id == "m1" })?.reactions, [],
                       "explicit empty list clears the stale counts")
        XCTAssertEqual(s.messages.first(where: { $0.id == "m2" })?.reactions, heart)
    }

    func testRefreshPreservesPendingEdit() async {
        let runner = P3aRunner([.success(p3aPage([p3aMsg("m1", "old")]))])
        let s = ConversationStore()
        s.coreRunner = runner
        s.historyCache = .memoryOnly()
        s.attachLiveForTesting(
            chatID: "c", messages: [p3aMsg("m1", "old", sender: "Owner")], ownName: "Owner")
        s.edit(messageID: "m1", text: "new body")
        XCTAssertEqual(s.messages.first?.content, "new body", "optimistic body applied")
        s.refresh()
        await settle(s)
        XCTAssertEqual(s.messages.first?.content, "new body",
                       "in-flight edit survives the page")
        runner.gate.signal() // release the parked edit call
    }

    func testRefreshPreservesPendingTombstone() async {
        let runner = P3aRunner([.success(p3aPage([p3aMsg("m1", "old")]))])
        let gate = DispatchSemaphore(value: 0)
        let s = ConversationStore()
        s.coreRunner = runner
        s.historyCache = .memoryOnly()
        s.deleteTransport = { _, _ in gate.wait(); throw P3aRunner.Fail() }
        s.attachLiveForTesting(
            chatID: "c", messages: [p3aMsg("m1", "old", sender: "Owner")], ownName: "Owner")
        s.deleteMessage(id: "m1")
        XCTAssertTrue(s.messages.first?.deleted == true, "optimistic tombstone applied")
        s.refresh()
        await settle(s)
        XCTAssertTrue(s.messages.first?.deleted == true, "tombstone survives the page")
        gate.signal() // release the parked delete call
    }

    func testOnHistoryReceivesEffectiveRows() async {
        let cache = MessageHistoryCache.memoryOnly()
        // Oldest-first: the older kept row precedes the updated newest one.
        cache.store(chatID: "c", messages: [p3aMsg("m2", "kept"), p3aMsg("m1", "old")],
                    pageToken: "tok")
        let runner = P3aRunner([.success(p3aPage([p3aMsg("m1", "edited")], token: nil))])
        let s = ConversationStore()
        s.coreRunner = runner
        s.historyCache = cache
        s.attachLiveForTesting(chatID: "other", messages: [], ownName: "Owner")
        var batches: [[ChatMessage]] = []
        s.onHistory = { _, msgs in batches.append(msgs) }
        s.open(chatID: "c", chatName: nil)
        await settle(s)
        XCTAssertFalse(batches.isEmpty)
        let last = batches.last ?? []
        XCTAssertTrue(last.contains(where: { $0.id == "m2" }),
                      "indexing/digest get the merged list, not the raw page")
        XCTAssertEqual(last.first(where: { $0.id == "m1" })?.content, "edited")
    }

    func testMeetingMergeLiveUpdateWinsOverHistory() {
        let history = [p3aMsg("m1", "old"), p3aMsg("m0", "snap")]
        let keeping = [p3aMsg("m1", "live"), p3aMsg("m2", "new")]
        let merged = MeetingChatStore.merge(
            history: history, keeping: keeping, liveIDs: ["m1", "m2"])
        XCTAssertEqual(merged.first(where: { $0.id == "m1" })?.content, "live")
        XCTAssertTrue(merged.contains(where: { $0.id == "m2" }))
        // Baseline snapshot rows the history supersedes still drop.
        let merged2 = MeetingChatStore.merge(
            history: history, keeping: [p3aMsg("m0", "stale-snap")],
            liveIDs: ["m2"])
        XCTAssertEqual(merged2.first(where: { $0.id == "m0" })?.content, "snap")
    }

    func testReplayAppliesTypedMutationsInPlace() {
        let base = [p3aMsg("m1", "page"), p3aMsg("m2", "page")]
        let out = ConversationStore.replayJournal(
            [], edits: [:],
            mutations: ["m1": p3aMsg("m1", "live")],
            deletes: ["m2"],
            reactions: [:],
            over: base)
        XCTAssertEqual(out.map(\.id), ["m1"], "deletes drop, mutations replace in place")
        XCTAssertEqual(out.first?.content, "live")
    }
}
