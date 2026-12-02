// MsgS10cTests.swift — msg-s10c lane: Part 1 §10 bullets 13-18.
//
// F13 account-window blocked open; F14 strict horizon/exclusion +
// unified channel check; F15 per-segment link encoding + message route;
// F16/F17 card + mine bounds, visibility, fallback, https gate, purge.
// F18 tombstone a11y lives in BetterTeamsUITests (MessageRowView).
//
// Offline fixtures only; Western demo names.
import XCTest

@testable import OstMacCore

final class MsgS10cTests: XCTestCase {
    // MARK: - F13: side-window open refuses blocked chats

    @MainActor
    func testSideWindowOpenRefusesBlockedChat() {
        let blocked = BlockedStore(defaults: nil)
        blocked.block(chatID: "19:blocked@thread.v2", name: "Megan")
        let chats = ChatListViewModel(
            fetcher: { _ in ChatsResponse(ok: true, chats: []) },
            blocked: blocked)
        struct Boom: Error {}
        struct ThrowRunner: AccountCoreRunner {
            func run<T>(_ op: () throws -> T, accountID: String?) throws -> T { throw Boom() }
        }
        let graph = AccountWindowGraph(
            account: AccountRecord(id: "acct-s10c", displayName: "S10C"),
            chats: chats, runner: ThrowRunner())
        graph.open(chatID: "19:blocked@thread.v2", chatName: "Megan")
        XCTAssertNil(graph.openChatID)
        graph.open(chatID: "19:open@thread.v2", chatName: "Ava")
        XCTAssertEqual(graph.openChatID, "19:open@thread.v2")
    }

    // MARK: - F14: strict horizon

    func testHorizonMalformedIsUnknown() {
        XCTAssertNil(ChatListSeed.horizon("abc"))
        XCTAssertNil(ChatListSeed.horizon("abc;def;ghi"))
        XCTAssertNil(ChatListSeed.horizon("1"))
        XCTAssertNil(ChatListSeed.horizon("1;2;3;4"))
        XCTAssertNil(ChatListSeed.horizon("1;x"))
        XCTAssertNil(ChatListSeed.horizon(""))
        XCTAssertNil(ChatListSeed.horizon(nil))
    }

    func testHorizonWireShapesStillParse() {
        XCTAssertEqual(ChatListSeed.horizon("1;2;3")?.readMs, 1)
        XCTAssertEqual(ChatListSeed.horizon("1;2;1760000000100")?.messageID, 1_760_000_000_100)
        XCTAssertEqual(ChatListSeed.horizon("1;2;3")?.messageID, 0)
        XCTAssertEqual(ChatListSeed.horizon("5;0")?.readMs, 5)
    }

    func testMalformedHorizonIsNotUnread() {
        // Unknown horizon leaves the store alone (nil), never an
        // unread verdict from a zero read stamp.
        let verdict = ChatListSeed.isUnread(
            horizon: "nope", lastMessageID: "1760000000100",
            lastMessageTime: nil, messageType: "Text", fromOwner: false)
        XCTAssertNil(verdict)
    }

    // MARK: - F14: strict/normalized exclusion

    func testExclusionMalformedLeaveIsNotLeft() {
        let plain = ChatListFilter.exclusion(
            id: "19:a@thread.v2", threadType: "chat", productThreadType: "Chat",
            hidden: nil, lastJoinAt: nil, lastLeaveAt: "oops",
            isEmpty: "false", hasLastMessage: true)
        XCTAssertNil(plain)
        let malformedJoin = ChatListFilter.exclusion(
            id: "19:a@thread.v2", threadType: "chat", productThreadType: "Chat",
            hidden: nil, lastJoinAt: "oops", lastLeaveAt: "200",
            isEmpty: "false", hasLastMessage: true)
        XCTAssertNil(malformedJoin)
    }

    func testExclusionLeaveStillVerdicts() {
        XCTAssertEqual(
            ChatListFilter.exclusion(
                id: "19:l@thread.v2", threadType: "chat", productThreadType: "Chat",
                hidden: nil, lastJoinAt: "100", lastLeaveAt: "200",
                isEmpty: "false", hasLastMessage: true),
            .left)
        XCTAssertNil(ChatListFilter.exclusion(
            id: "19:r@thread.v2", threadType: "chat", productThreadType: "Chat",
            hidden: nil, lastJoinAt: "300", lastLeaveAt: "200",
            isEmpty: "false", hasLastMessage: true))
    }

    func testExclusionCoversSkypeAndCasing() {
        func channel(_ id: String) -> ChatListFilter.Exclusion? {
            ChatListFilter.exclusion(
                id: id, threadType: "chat", productThreadType: "Chat",
                hidden: nil, lastJoinAt: nil, lastLeaveAt: nil,
                isEmpty: "false", hasLastMessage: true)
        }
        XCTAssertEqual(channel("19:c@thread.skype"), .channel)
        XCTAssertEqual(channel("19:c@THREAD.SKYPE"), .channel)
        XCTAssertEqual(channel("  19:c@thread.tacv2  "), .channel)
        XCTAssertEqual(channel("19:c@THREAD.TACV2"), .channel)
    }

    func testChannelIDUnifiesSkype() {
        XCTAssertTrue(ChannelTabsStore.isChannelID("19:c@thread.tacv2"))
        XCTAssertTrue(ChannelTabsStore.isChannelID("19:c@thread.skype"))
        XCTAssertTrue(ChannelTabsStore.isChannelID(" 19:c@THREAD.SKYPE "))
        XCTAssertFalse(ChannelTabsStore.isChannelID("19:g@thread.v2"))
        // Mining and the tabs row share the one check.
        XCTAssertTrue(CardActions.isChannelID("19:c@thread.skype"))
        XCTAssertFalse(CardActions.isChannelID("19:g@thread.v2"))
    }

    // MARK: - F15: link encoding + message route

    func testFallbackLinkEncodesSegments() {
        XCTAssertEqual(
            CardActions.encodeLinkSegment("19:a/b?c@thread.v2"),
            "19:a%2Fb%3Fc@thread.v2")
        let url = CardActions.fallbackURL(
            chatID: "19:a/b?c@thread.v2", messageID: "1/2?3")
        XCTAssertEqual(
            url.absoluteString,
            "https://teams.microsoft.com/l/chat/19:a%2Fb%3Fc@thread.v2/conversations")
    }

    func testFallbackShapesPinned() {
        XCTAssertEqual(
            CardActions.fallbackURL(
                chatID: "19:abc@thread.tacv2", messageID: "1758552345000").absoluteString,
            "https://teams.microsoft.com/l/message/19:abc@thread.tacv2/1758552345000")
        XCTAssertEqual(
            CardActions.fallbackURL(
                chatID: "19:abc@thread.v2", messageID: "123").absoluteString,
            "https://teams.microsoft.com/l/chat/19:abc@thread.v2/conversations")
    }

    func testMessageURLNamesTheMessage() {
        // A message Copy Link must use the message route for chats too.
        XCTAssertEqual(
            CardActions.messageURL(
                chatID: "19:abc@thread.v2", messageID: "123").absoluteString,
            "https://teams.microsoft.com/l/message/19:abc@thread.v2/123")
        XCTAssertEqual(
            CardActions.messageURL(chatID: nil, messageID: "1"),
            CardActions.teamsHomeURL)
        XCTAssertEqual(
            CardActions.messageURL(chatID: "19:a@thread.v2", messageID: " "),
            CardActions.teamsHomeURL)
    }

    func testMessageURLRoundTripsNontrivialIDs() {
        let chat = "19:a/b?c@thread.v2"
        let msg = "12/34?x y"
        let url = CardActions.messageURL(chatID: chat, messageID: msg)
        // Router-side decode recovers both ids exactly (URL.path
        // itself decodes %2F, so split the still-encoded absolute form).
        let abs = url.absoluteString
        let host = "https://teams.microsoft.com"
        XCTAssertTrue(abs.hasPrefix(host))
        let segs = abs.dropFirst(host.count).split(separator: "/").map(String.init)
        XCTAssertEqual(segs.count, 4)
        XCTAssertEqual(segs[2].removingPercentEncoding, chat)
        XCTAssertEqual(segs[3].removingPercentEncoding, msg)
    }

    // MARK: - F16/F17: bounds, visibility, fallback, https, purge

    // Result contract (at most maxCards); the lazy cap-then-parse
    // itself is code-visible in cardsUncached.
    func testCardsResultCapped() {
        let atts = (0 ..< 15).map { i in
            #"{"contentType":"application/vnd.microsoft.card.adaptive","content":{"type":"AdaptiveCard","body":[{"type":"TextBlock","text":"t\#(i)"}]}}"#
        }.joined(separator: ",")
        let raw = #"{"attachments":[\#(atts)]}"#
        AdaptiveCard.resetCardsCache()
        let out = AdaptiveCard.cardsUncached(fromRaw: raw)
        XCTAssertEqual(out.count, AdaptiveCard.maxCards)
    }

    func testCardsOversizeRawYieldsNothing() {
        AdaptiveCard.resetCardsCache()
        let big = "{\"type\":\"AdaptiveCard\",\"body\":["
            + String(repeating: "{\"type\":\"TextBlock\",\"text\":\"x\"},", count: 20_000)
            + "{\"type\":\"TextBlock\",\"text\":\"x\"}]}"
        XCTAssertGreaterThan(big.utf8.count, AdaptiveCard.maxRawBytes)
        XCTAssertTrue(AdaptiveCard.cards(fromRaw: big).isEmpty)
        XCTAssertTrue(CardActions.actions(fromRaw: big).isEmpty)
    }

    func testParseTotalActionCapMarksFallback() {
        let top = (0 ..< 6).map {
            #"{"type":"Action.OpenUrl","title":"t\#( $0 )","url":"https://h/\#( $0 )"}"#
        }.joined(separator: ",")
        let set = (0 ..< 6).map {
            #"{"type":"Action.OpenUrl","title":"s\#( $0 )","url":"https://h/s\#( $0 )"}"#
        }.joined(separator: ",")
        let raw = #"{"type":"AdaptiveCard","body":[{"type":"ActionSet","actions":[\#(set)]}],"actions":[\#(top)]}"#
        AdaptiveCard.resetCardsCache()
        let cards = AdaptiveCard.cards(fromRaw: raw)
        XCTAssertEqual(cards.count, 1)
        // Per-set caps are not a card cap: 6 top + 6 set must not
        // all append; the unexamined rest marks fallback.
        XCTAssertEqual(cards[0].actions.count, AdaptiveCard.maxActions)
        XCTAssertTrue(cards[0].needsFallback)
    }

    func testHTTPOpenURLMarksFallback() {
        CardActions.resetActionsCache()
        let set = CardActions.actions(fromRaw:
            #"{"type":"AdaptiveCard","actions":[{"type":"Action.OpenUrl","title":"H","url":"http://h/x"}]}"#)
        XCTAssertTrue(set.openURLs.isEmpty)
        XCTAssertTrue(set.needsTeamsFallback)
        XCTAssertNil(AdaptiveCard.linkTarget(for: "http://h/x"))
        XCTAssertNotNil(AdaptiveCard.linkTarget(for: "https://h/x"))
    }

    func testNestedUnsupportedMarksFallback() {
        AdaptiveCard.resetCardsCache()
        let raw = #"{"type":"AdaptiveCard","body":[{"type":"Container","id":"c","items":[{"type":"Container","items":[{"type":"TextBlock","text":"deep"}]}]}]}"#
        let cards = AdaptiveCard.cards(fromRaw: raw)
        XCTAssertEqual(cards.count, 1)
        XCTAssertTrue(cards[0].needsFallback)
    }

    func testInitialVisibilityModeled() {
        AdaptiveCard.resetCardsCache()
        let raw = #"{"type":"AdaptiveCard","body":[{"type":"TextBlock","id":"shown","text":"hi"},{"type":"TextBlock","id":"hid","text":"shh","isVisible":false}]}"#
        let cards = AdaptiveCard.cards(fromRaw: raw)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards[0].initiallyHiddenIDs, ["hid"])
    }

    func testMineStopsAtButtonCapWithFallback() {
        CardActions.resetActionsCache()
        let acts = (1 ... 9).map {
            #"{"type":"Action.OpenUrl","title":"L\#( $0 )","url":"https://h/\#( $0 )"}"#
        }.joined(separator: ",")
        let set = CardActions.actions(fromRaw:
            #"{"type":"AdaptiveCard","actions":[\#(acts)]}"#)
        XCTAssertEqual(set.openURLs.count, CardActions.maxButtons)
        // Truncation leaves unexamined actions: fallback stays honest.
        XCTAssertTrue(set.needsTeamsFallback)
    }

    func testPurgeDropsPersonalCaches() {
        let raw = #"{"type":"AdaptiveCard","body":[{"type":"TextBlock","text":"p"}],"actions":[{"type":"Action.OpenUrl","title":"P","url":"https://h/p"}]}"#
        AdaptiveCard.resetCardsCache()
        CardActions.resetActionsCache()
        _ = AdaptiveCard.cards(fromRaw: raw)
        _ = CardActions.actions(fromRaw: raw)
        XCTAssertEqual(AdaptiveCard.cardsComputes, 1)
        XCTAssertEqual(CardActions.actionsComputes, 1)
        _ = AdaptiveCard.cards(fromRaw: raw)
        _ = CardActions.actions(fromRaw: raw)
        XCTAssertEqual(AdaptiveCard.cardsComputes, 1)
        XCTAssertEqual(CardActions.actionsComputes, 1)
        AdaptiveCard.purgeCache()
        CardActions.purgeCache()
        _ = AdaptiveCard.cards(fromRaw: raw)
        _ = CardActions.actions(fromRaw: raw)
        XCTAssertEqual(AdaptiveCard.cardsComputes, 2)
        XCTAssertEqual(CardActions.actionsComputes, 2)
        AdaptiveCard.resetCardsCache()
        CardActions.resetActionsCache()
    }
}
