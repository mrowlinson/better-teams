// ReviewDel3BehaviorTests.swift — review-del3 lane (D7/D8/D9): regression
// tests through stable (pre-existing) APIs only, so they compile against
// the unfixed tree (where they FAIL) and the fixed tree (where they pass).
// New-API unit tests live in ReviewDel3Tests.swift.
import Foundation
import XCTest

@testable import OstMacCore

/// Core runner that blocks every call on a gate, then throws (stands in
/// for a slow failing server without network).
private final class GateRunner: AccountCoreRunner, @unchecked Sendable {
    let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private(set) var calls = 0
    func run<T>(_ op: () throws -> T, accountID: String?) throws -> T {
        lock.withLock { calls += 1 }
        gate.wait()
        throw URLError(.timedOut)
    }
}

/// Delete wire that blocks the first call on a gate, then throws.
private final class HoldDeleteWire: @unchecked Sendable {
    let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private(set) var calls = 0
    func send(_ chat: String, _ id: String) throws {
        lock.withLock { calls += 1 }
        gate.wait()
        throw URLError(.timedOut)
    }
}

/// Delete wire that fails after a delay (lets a short fade fire first).
private final class SlowFailDeleteWire: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls = 0
    let delay: TimeInterval
    init(delay: TimeInterval = 0.3) { self.delay = delay }
    func send(_ chat: String, _ id: String) throws {
        lock.withLock { calls += 1 }
        Thread.sleep(forTimeInterval: delay)
        throw URLError(.timedOut)
    }
}

/// Delete wire that always succeeds.
private final class OkDeleteWire: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls = 0
    func send(_ chat: String, _ id: String) throws {
        lock.withLock { calls += 1 }
    }
}

/// Lock-guarded counter for SendTransport fakes (distinct ids per post).
private final class Del3Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ value: Int) { self.value = value }
    func bump() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

@MainActor
final class ReviewDel3BehaviorTests: XCTestCase {
    private func richMessage(id: String = "m1") -> ChatMessage {
        ChatMessage(
            id: id, sender: "Owner", timestamp: "2026-09-29T10:00:00Z",
            content: "keep me", isOwn: true, raw: "<p>keep me</p>",
            edited: true,
            reactions: [ReactionCount(emoji: "👍", count: 2)],
            reply_to: "p0", deleted: false, clientMessageID: "cmid-1",
            importance: "high", subject: "Subj",
            mentionEntities: [ChatMention(id: "u1", display: "U", kind: "k")],
            loopCards: #"{"cards":1}"#)
    }

    private func liveStore(
        messages: [ChatMessage] = [], ownName: String? = "Owner",
        chatID: String = "19:chat@thread.v2"
    ) -> ConversationStore {
        let s = ConversationStore()
        s.attachLiveForTesting(chatID: chatID, messages: messages, ownName: ownName)
        return s
    }

    // MARK: - D7 ownership + rollback

    func testStampOwnershipRejectsEmptyNames() {
        let empty = ChatMessage(id: "m", sender: "", timestamp: "t", content: "x")
        let named = ChatMessage(id: "n", sender: "A", timestamp: "t", content: "x")
        // Empty own name stamps nothing — even empty senders.
        XCTAssertFalse(ConversationStore.stampOwnership([empty], ownName: "")[0].isOwn)
        XCTAssertFalse(ConversationStore.stampOwnership([named], ownName: "")[0].isOwn)
        XCTAssertFalse(ConversationStore.stampOwnership([named], ownName: nil)[0].isOwn)
        // A named owner never owns an empty sender.
        XCTAssertFalse(ConversationStore.stampOwnership([empty], ownName: "A")[0].isOwn)
        // Exact matches still stamp.
        XCTAssertTrue(ConversationStore.stampOwnership([named], ownName: "A")[0].isOwn)
    }

    func testEditRefusesForeignTombstonedAndPendingRows() {
        let runner = GateRunner()
        let foreign = ChatMessage(id: "f", sender: "Stranger", timestamp: "t", content: "theirs")
        let tomb = ConversationStore.applyingDelete(
            id: "m1",
            to: [ChatMessage(id: "m1", sender: "Owner", timestamp: "t", content: "mine", isOwn: true)])[0]
        let pending = ChatMessage(
            id: "pending-cmid-9", sender: "Me", timestamp: "t", content: "sending",
            isOwn: true, clientMessageID: "cmid-9")
        let s = liveStore(messages: [foreign, tomb, pending])
        s.coreRunner = runner
        s.edit(messageID: "f", text: "hijack")
        s.edit(messageID: "m1", text: "resurrect")
        s.edit(messageID: "pending-cmid-9", text: "rewrite")
        XCTAssertEqual(runner.calls, 0, "no core call for non-editable rows")
        XCTAssertNil(s.error)
        XCTAssertEqual(s.messages.first(where: { $0.id == "f" })?.content, "theirs")
        XCTAssertTrue(s.messages.first(where: { $0.id == "m1" })?.deleted ?? false)
        XCTAssertEqual(s.messages.first(where: { $0.id == "pending-cmid-9" })?.content, "sending")
    }

    func testFailedEditDoesNotRewriteAnotherChatsRow() async {
        let runner = GateRunner()
        let own = ChatMessage(id: "m1", sender: "Owner", timestamp: "t", content: "orig", isOwn: true)
        let s = liveStore(messages: [own])
        s.coreRunner = runner
        s.edit(messageID: "m1", text: "v2")
        await TestWait.until { runner.calls == 1 }
        XCTAssertEqual(s.messages.first(where: { $0.id == "m1" })?.content, "v2")
        // Switch chats before the failure lands (same message id, other row).
        s.close()
        let other = ChatMessage(
            id: "m1", sender: "Intruder", timestamp: "t", content: "other text")
        s.attachLiveForTesting(chatID: "19:other@thread.v2", messages: [other], ownName: "Owner")
        runner.gate.signal()
        // Superseded attempts stay silent (message.md P2 §3): the error
        // banner belongs to the attempt's own thread, which is gone.
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(s.error, "an obsolete edit stays silent")
        XCTAssertEqual(
            s.messages.first(where: { $0.id == "m1" }), other,
            "a late failure must not rewrite another chat's row")
    }

    func testFailedDeleteDoesNotRewriteAnotherChatsRow() async {
        let wire = HoldDeleteWire()
        let own = ChatMessage(id: "m1", sender: "Owner", timestamp: "t", content: "keep me", isOwn: true)
        let s = liveStore(messages: [own])
        s.deleteTransport = { chat, id in try wire.send(chat, id) }
        s.deleteMessage(id: "m1")
        await TestWait.until { wire.calls == 1 }
        XCTAssertTrue(s.messages.first(where: { $0.id == "m1" })?.deleted ?? false)
        // Switch chats before the failure lands (same message id, other row).
        s.close()
        let other = ChatMessage(id: "m1", sender: "Intruder", timestamp: "t", content: "other text")
        s.attachLiveForTesting(chatID: "19:other@thread.v2", messages: [other], ownName: "Owner")
        wire.gate.signal()
        // Superseded attempts stay silent (message.md P2 §3): no error,
        // no failed flag on the new thread.
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(s.error, "an obsolete delete stays silent")
        XCTAssertFalse(s.deleteFailedIDs.contains("m1"))
        XCTAssertEqual(
            s.messages.first(where: { $0.id == "m1" }), other,
            "a late failure must not rewrite another chat's row")
    }

    func testLateDeleteFailureCannotRestoreAFadedRow() async {
        // Short fade + slow failure: pre-ack the fade must not drop the
        // row out from under the pending rollback.
        let wire = SlowFailDeleteWire(delay: 0.3)
        let own = ChatMessage(id: "m1", sender: "Owner", timestamp: "t", content: "keep me", isOwn: true)
        let s = liveStore(messages: [own])
        s.deleteTransport = { chat, id in try wire.send(chat, id) }
        s.tombstoneFadeNanos = 50_000_000
        s.deleteMessage(id: "m1", isOneToOne: true)
        await TestWait.until { s.deleteFailedIDs.contains("m1") }
        guard s.messages.count == 1 else {
            XCTFail("failed delete restores the row; no pre-ack fade (count \(s.messages.count))")
            return
        }
        XCTAssertEqual(s.messages[0].content, "keep me")
        XCTAssertFalse(s.messages[0].deleted)
    }

    func testConfirmedDeleteFiresOnDeleteAndFadesAfterward() async {
        let wire = OkDeleteWire()
        let own = ChatMessage(id: "m1", sender: "Owner", timestamp: "t", content: "bye", isOwn: true)
        let s = liveStore(messages: [own])
        s.deleteTransport = { chat, id in try wire.send(chat, id) }
        var fired: [(String, String)] = []
        s.onDelete = { fired.append(($0, $1)) }
        s.tombstoneFadeNanos = 50_000_000
        s.deleteMessage(id: "m1", isOneToOne: true)
        await TestWait.until { wire.calls == 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(fired.count, 1, "confirmation drops the index doc")
        XCTAssertEqual(fired.first?.1, "m1")
        await TestWait.until { s.messages.isEmpty }
        XCTAssertTrue(s.messages.isEmpty, "confirmed 1:1 tombstone fades")
    }

    func testFailedDeleteKeepsRichCardPayloadOnMidFlightEdit() {
        // A realtime edit landing on the tombstone survives the rollback
        // along with the snapshot's parsed payload (raw/cards), which the
        // tombstone itself had cleared.
        let before = richMessage()
        var tomb = before
        tomb.content = ""
        tomb.raw = nil
        tomb.reactions = []
        tomb.edited = false
        tomb.loopCards = nil
        tomb.subject = nil
        tomb.mentionEntities = nil
        tomb.deleted = true
        var edited = tomb
        edited.content = "edited while deleting"
        edited.edited = true
        let out = ConversationStore.restoringAfterFailedDelete(before: before, current: edited)
        XCTAssertEqual(out.content, "edited while deleting")
        XCTAssertTrue(out.edited)
        XCTAssertFalse(out.deleted)
        XCTAssertEqual(out.raw, before.raw, "snapshot payload survives a mid-flight edit")
        XCTAssertEqual(out.loopCards, before.loopCards)
        XCTAssertEqual(out.subject, before.subject)
        XCTAssertEqual(out.mentionEntities, before.mentionEntities)
        XCTAssertEqual(out.importance, before.importance)
    }

    func testIngestDeletedFiresOnDeleteAndTombstoneLeaksNothing() {
        let s = ConversationStore()
        var fired: [(String, String)] = []
        s.onDelete = { fired.append(($0, $1)) }
        s.showDemo(
            chatID: "c1", chatName: "C",
            messages: [richMessage()])
        s.ingestDeleted(id: "m1")
        XCTAssertEqual(fired.count, 1, "peer deletes drop the index doc too")
        XCTAssertEqual(fired.first?.0, "c1")
        XCTAssertEqual(fired.first?.1, "m1")
        let tomb = s.messages.first(where: { $0.id == "m1" })
        XCTAssertNotNil(tomb)
        XCTAssertTrue(tomb?.deleted ?? false)
        XCTAssertNil(tomb?.loopCards)
        XCTAssertNil(tomb?.subject)
        XCTAssertNil(tomb?.mentionEntities)
        XCTAssertEqual(
            MessageActions.copyText(for: tomb!), "",
            "tombstone copies nothing")
    }

    // MARK: - D8 reactions

    func testPeerOnlyHeartToggleAdds() {
        // Seeded demo owner ("Me" = 8:orgid:demo-u-me) + a foreign thread:
        // the peer-only heart must ADD on first click, never remove.
        let s = ConversationStore.demo()
        s.showDemo(
            chatID: "demo-react", chatName: "R",
            messages: DemoData.reactionsMessages())
        guard let heart = s.messages[0].reactions.first(where: { $0.emoji == "❤️" }) else {
            XCTFail("demo thread lost its peer-only heart")
            return
        }
        XCTAssertEqual(heart.count, 1)
        XCTAssertFalse(heart.reactors.map(\.id).contains("8:orgid:demo-u-me"))
        s.toggleReaction(messageID: s.messages[0].id, emoji: "❤️")
        XCTAssertEqual(
            s.messages[0].reactions.first(where: { $0.emoji == "❤️" })?.count, 2,
            "first click on a peer-only heart adds")
        // Second click removes what we added (own-held state, not the peer's).
        s.toggleReaction(messageID: s.messages[0].id, emoji: "❤️")
        XCTAssertEqual(
            s.messages[0].reactions.first(where: { $0.emoji == "❤️" })?.count, 1)
    }

    func testToggleRemovesOwnHeart() {
        let s = ConversationStore.demo()
        s.showDemo(
            chatID: "demo-react", chatName: "R",
            messages: DemoData.reactionsMessages())
        // 👍 names the seeded owner: the first click removes mine.
        s.toggleReaction(messageID: s.messages[0].id, emoji: "👍")
        XCTAssertEqual(
            s.messages[0].reactions.first(where: { $0.emoji == "👍" })?.count, 2)
    }

    func testServerCountsPatchWinsOverFailedOptimisticAdd() async {
        let runner = GateRunner()
        let peer = Reactor(id: "8:orgid:peer-1", name: "Peer")
        let row = ChatMessage(
            id: "m1", sender: "A", timestamp: "t", content: "hi",
            reactions: [ReactionCount(emoji: "👍", count: 1, reactors: [peer])])
        let s = liveStore(messages: [row], ownName: nil)
        s.coreRunner = runner
        s.react(messageID: "m1", emoji: "👍")
        await TestWait.until { runner.calls == 1 }
        XCTAssertEqual(s.messages[0].reactions.first?.count, 2, "optimistic add")
        // A newer server patch lands before the failure: counts truth moves on.
        s.applyReactions(
            id: "m1",
            reactions: [ReactionCount(
                emoji: "👍", count: 3,
                reactors: [peer, Reactor(id: "8:orgid:peer-2", name: "P2"),
                           Reactor(id: "8:orgid:peer-3", name: "P3")])])
        runner.gate.signal()
        await TestWait.until { s.error != nil }
        XCTAssertEqual(
            s.messages[0].reactions.first?.count, 3,
            "a newer server patch is never blindly reversed")
    }

    // MARK: - D9 snapshots

    func testHistoryDiskRoundTripPreservesSemantics() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("del3-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tomb = ChatMessage(
            id: "m2", sender: "A", timestamp: "t", content: "", deleted: true)
        let cache = MessageHistoryCache(directory: dir)
        cache.store(chatID: "c", messages: [richMessage(), tomb], pageToken: "tok")
        cache.flush()
        let back = try XCTUnwrap(MessageHistoryCache(directory: dir).load(chatID: "c"))
        XCTAssertEqual(back.messages, [richMessage(), tomb], "model values round-trip")
        // Offline load without whoami: ownership stays false, the rest survives.
        let restamped = ConversationStore.stampOwnership(back.messages, ownName: nil)
        XCTAssertFalse(restamped[0].isOwn)
        XCTAssertTrue(restamped[0].edited)
        XCTAssertEqual(restamped[0].loopCards, #"{"cards":1}"#)
        XCTAssertTrue(restamped[1].deleted)
    }

    func testLegacyWireCacheStillLoads() throws {
        // Pre-D9 disk form (bare wire array): loads with flags false.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("del3-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        struct LegacyDiskEntry: Codable {
            var messages: [ChatMessage]
            var pageToken: String?
            var endOfHistory: Bool
        }
        let payload = try JSONEncoder().encode(LegacyDiskEntry(
            messages: [ChatMessage(id: "m1", sender: "A", timestamp: "t", content: "hi")],
            pageToken: nil, endOfHistory: false))
        try payload.write(to: dir.appendingPathComponent(MessageHistoryCache.fileName(for: "c")))
        let back = MessageHistoryCache(directory: dir).load(chatID: "c")
        XCTAssertEqual(back?.messages.map(\.id), ["m1"])
        XCTAssertEqual(back?.messages.first?.content, "hi")
    }

    func testArchiveRoundTripPreservesSemantics() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("del3-\(UUID().uuidString).omar")
        defer { try? FileManager.default.removeItem(at: url) }
        try ArchiveStore.export([richMessage()], to: url)
        let (back, _) = try ArchiveStore.load(from: url)
        XCTAssertEqual(back, [richMessage()], "archive keeps model values")
    }

    func testConfirmSentKeepsCardsImportanceSubject() async throws {
        let s = liveStore()
        // Distinct server ids per post (a shared id would dedupe the rows).
        let nextID = Del3Counter(100)
        s.sendTransport = SendTransport(
            post: { _ in "S\(nextID.bump())" }, find: { _, _ in nil })
        s.send(text: "hi", importance: .important, subject: "Subj")
        s.sendLoop(componentURL: "https://loop.example/x", text: "see this")
        await TestWait.until { s.messages.allSatisfy({ !$0.id.hasPrefix("pending-") }) }
        let plain = try XCTUnwrap(s.messages.first(where: { $0.content == "hi" }))
        XCTAssertEqual(plain.importance, "high", "wire value for .important")
        XCTAssertEqual(plain.subject, "Subj")
        let loop = try XCTUnwrap(s.messages.first(where: { !$0.content.isEmpty && $0.content != "hi" }))
        XCTAssertNotNil(loop.loopCards, "cards survive confirmation")
        XCTAssertTrue(loop.loopCards?.contains("loop.example") ?? false)
    }
}
