// ReviewDel3Tests.swift — review-del3 lane (D7/D8/D9): unit tests for the
// new APIs (stable ownership, own-held reactions, versioned snapshots).
// These reference post-fix symbols; the pre-fix proof lives in
// ReviewDel3BehaviorTests.swift (stable APIs only).
import Foundation
import XCTest

@testable import OstMacCore

@MainActor
final class ReviewDel3Tests: XCTestCase {
    // MARK: - D7 stable ownership

    func testIsOwnSenderNeverMatchesEmpty() {
        XCTAssertTrue(ConversationStore.isOwnSender("A", ownName: "A"))
        XCTAssertFalse(ConversationStore.isOwnSender("A", ownName: "B"))
        XCTAssertFalse(ConversationStore.isOwnSender("", ownName: ""))
        XCTAssertFalse(ConversationStore.isOwnSender("", ownName: "A"))
        XCTAssertFalse(ConversationStore.isOwnSender("A", ownName: ""))
        XCTAssertFalse(ConversationStore.isOwnSender("A", ownName: nil))
    }

    func testAdoptIdentityCarriesStableID() {
        let s = ConversationStore()
        s.adoptIdentity(displayName: "Owner", userID: "gid-1")
        XCTAssertEqual(s.ownUserID, "gid-1")
        s.adoptIdentity(displayName: "Owner")
        XCTAssertNil(s.ownUserID, "unknown id fails closed")
        s.adoptIdentity(displayName: "Owner", userID: "gid-1")
        s.clearIdentity()
        XCTAssertNil(s.ownUserID)
    }

    // MARK: - D8 stable-id reactions

    func testOwnerEmojisMatchesAcrossIDForms() {
        let list = [
            ReactionCount(
                emoji: "👍", count: 2,
                reactors: [Reactor(id: "8:orgid:ABC", name: "Me"),
                           Reactor(id: "8:orgid:peer-1", name: "Peer")]),
            ReactionCount(emoji: "❤️", count: 1),
        ]
        // Graph id matches the MRI's object id (oid case-insensitive,
        // same normalization the roster owner checks use).
        XCTAssertEqual(
            ConversationStore.ownerEmojis(in: list, ownID: "abc"), ["👍"])
        XCTAssertEqual(
            ConversationStore.ownerEmojis(in: list, ownID: "8:orgid:abc"), ["👍"])
        XCTAssertTrue(ConversationStore.ownerEmojis(in: list, ownID: nil).isEmpty)
        XCTAssertTrue(ConversationStore.ownerEmojis(in: list, ownID: "gid-other").isEmpty)
        XCTAssertTrue(
            ConversationStore.ownerEmojis(in: list, ownID: "").isEmpty,
            "blank owner never matches")
    }

    func testHasOwnReactionPrefersSessionStateOverLists() {
        let s = ConversationStore.demo()
        // Unknown message: absent.
        XCTAssertFalse(s.hasOwnReaction(messageID: "nope", emoji: "👍"))
        // Empty demo bubble: session state decides after an optimistic add.
        let id = ConversationStore.demoMessages[0].id
        XCTAssertFalse(s.hasOwnReaction(messageID: id, emoji: "🎉"))
        s.react(messageID: id, emoji: "🎉")
        XCTAssertTrue(s.hasOwnReaction(messageID: id, emoji: "🎉"))
        s.removeReaction(messageID: id, emoji: "🎉")
        XCTAssertFalse(s.hasOwnReaction(messageID: id, emoji: "🎉"))
    }

    func testHasOwnReactionMatchesStableIDInServerLists() {
        let s = ConversationStore.demo()
        s.showDemo(
            chatID: "demo-react", chatName: "R",
            messages: DemoData.reactionsMessages())
        let id = s.messages[0].id
        // 👍 names the seeded owner; ❤️ is peer-only.
        XCTAssertTrue(s.hasOwnReaction(messageID: id, emoji: "👍"))
        XCTAssertFalse(s.hasOwnReaction(messageID: id, emoji: "❤️"))
        // Server reconciliation keeps the caller's hold, drops the peer's.
        s.applyReactions(id: id, reactions: s.messages[0].reactions)
        XCTAssertTrue(s.hasOwnReaction(messageID: id, emoji: "👍"))
        XCTAssertFalse(s.hasOwnReaction(messageID: id, emoji: "❤️"))
    }

    func testRevertKeepsNewerServerCounts() {
        let s = ConversationStore.demo()
        let id = ConversationStore.demoMessages[0].id
        let before: [ReactionCount] = []
        // Superseded (server moved on): the newer list stands.
        s.applyReactions(id: id, reactions: [ReactionCount(emoji: "👍", count: 5)])
        s.revertReaction(messageID: id, emoji: "👍", added: true, before: before)
        XCTAssertEqual(s.messages[0].reactions.first?.count, 5)
        // Unmoved (still our optimistic result): the snapshot restores.
        s.applyReactions(id: id, reactions: [ReactionCount(emoji: "👍", count: 1)])
        s.revertReaction(messageID: id, emoji: "👍", added: true, before: before)
        XCTAssertTrue(s.messages[0].reactions.isEmpty)
    }

    // MARK: - D9 versioned snapshots

    private func richMessage() -> ChatMessage {
        ChatMessage(
            id: "m1", sender: "Owner", timestamp: "2026-09-29T10:00:00Z",
            content: "keep me", isOwn: true, raw: "<p>keep me</p>",
            edited: true,
            reactions: [ReactionCount(
                emoji: "👍", count: 2,
                reactors: [Reactor(id: "8:orgid:a", name: "A")])],
            reply_to: "p0", deleted: false, clientMessageID: "cmid-1",
            importance: "high", subject: "Subj",
            mentionEntities: [ChatMention(id: "u1", display: "U", kind: "k")],
            loopCards: #"{"cards":1}"#)
    }

    func testStoredMessageRoundTripsEveryField() throws {
        let m = richMessage()
        let back = try JSONDecoder().decode(
            StoredChatMessage.self, from: JSONEncoder().encode(StoredChatMessage(m)))
        XCTAssertEqual(back.message, m)
        // And a tombstone round-trips too.
        var tomb = m
        tomb.content = ""
        tomb.deleted = true
        let backTomb = try JSONDecoder().decode(
            StoredChatMessage.self, from: JSONEncoder().encode(StoredChatMessage(tomb)))
        XCTAssertEqual(backTomb.message, tomb)
    }

    func testStoredMessageReadsLegacyWireLines() throws {
        // Pre-D9 lines (no version, no flags) decode with flags false.
        let wire = Data(#"{"id":"m1","sender":"A","timestamp":"t","content":"hi"}"#.utf8)
        let back = try JSONDecoder().decode(StoredChatMessage.self, from: wire)
        XCTAssertEqual(back.message.sender, "A")
        XCTAssertFalse(back.message.isOwn)
        XCTAssertFalse(back.message.edited)
        XCTAssertFalse(back.message.deleted)
    }

    func testStoredMessageRejectsUnknownVersions() {
        let data = Data(#"{"v":99,"id":"m1","sender":"A","timestamp":"t","content":"hi"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(StoredChatMessage.self, from: data))
    }

    func testChatSnapshotRoundTripsAndFallsBack() throws {
        let msgs = [richMessage()]
        let back = try ChatSnapshot.decode(ChatSnapshot.encode(msgs))
        XCTAssertEqual(back, msgs)
        // Legacy bare wire array: flags false, exactly the old behavior.
        let wireData = try JSONEncoder().encode([ChatMessage(
            id: "m1", sender: "A", timestamp: "t", content: "hi")])
        let wireBack = try ChatSnapshot.decode(wireData)
        XCTAssertEqual(wireBack.map(\.id), ["m1"])
        XCTAssertFalse(wireBack[0].isOwn)
        // Corrupt data still throws.
        XCTAssertThrowsError(try ChatSnapshot.decode(Data("nope".utf8)))
    }

    func testChatSnapshotLinesRoundTripAndFallBack() throws {
        let m = richMessage()
        let back = try ChatSnapshot.decodeLine(ChatSnapshot.encodeLine(m))
        XCTAssertEqual(back, m)
        let wireLine = Data(#"{"id":"m1","sender":"A","timestamp":"t","content":"hi"}"#.utf8)
        XCTAssertEqual(try ChatSnapshot.decodeLine(wireLine).sender, "A")
        XCTAssertThrowsError(try ChatSnapshot.decodeLine(Data("nope".utf8)))
    }
}
