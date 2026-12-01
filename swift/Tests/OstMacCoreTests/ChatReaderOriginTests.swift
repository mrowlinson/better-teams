// ChatReaderOriginTests.swift — msg-p01 P2-B01: the production chat
// reader authenticates the destination before attaching credentials.
//
// A hostile region base, fallback base, page link or per-conversation id
// throws with ZERO requests recorded on the mock transport; allowlisted
// region overrides, fallback order and pagination still work (pinned by
// the pre-existing FfiLaterB4ChatsTests suite).
// Fixture tokens ONLY; stub fetchers; zero network.
import XCTest

@testable import OstMacCore

final class ChatReaderOriginTests: XCTestCase {
    static let now: UInt64 = 1_760_000_000
    static let csaURL =
        "https://teams.microsoft.com/api/csa/api/v1/teams/users/ME/conversations?view=mychats&pageSize=20"
    static let aggDefaultURL =
        "https://chatsvcagg.teams.microsoft.com/api/v2/users/ME/conversations?view=mychats&pageSize=20"
    static let svcDefaultURL =
        "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/conversations?view=mychats&pageSize=20"

    var store: MemoryTokenStore!
    var http: StubReadFetcher!
    var grants: StubGrantFetcher!

    override func setUp() {
        super.setUp()
        CoreReads.whoamiCacheClearAll()
        store = MemoryTokenStore(now: { Self.now })
        http = StubReadFetcher()
        http.testCase = self
        grants = StubGrantFetcher()
    }

    override func tearDown() {
        CoreReads.whoamiCacheClearAll()
        super.tearDown()
    }

    /// Fresh stub state per hostile input (calls must not accumulate
    /// across loop iterations).
    func reset() {
        CoreReads.whoamiCacheClearAll()
        store = MemoryTokenStore(now: { Self.now })
        http = StubReadFetcher()
        http.testCase = self
        grants = StubGrantFetcher()
    }

    func ctx() -> ReadContext {
        ReadContext(
            store: store, http: http, refresher: grants,
            now: { Self.now }
        )
    }

    func signIn(regionGtms: String? = nil) {
        let slots = TokenSlots(
            accessToken: StoredTokenValue(
                token: "FIXTURE-AAD", now: Self.now, expiresIn: 3_600
            ),
            refreshToken: "FIXTURE-RT",
            skypeToken: StoredTokenValue(
                token: "FIXTURE-SKYPE", now: Self.now, expiresIn: 3_600
            ),
            graphToken: StoredTokenValue(
                token: "FIXTURE-GRAPH", now: Self.now, expiresIn: 3_600
            ),
            regionGtms: regionGtms
        )
        try! store.save(slots, profile: "default")
    }

    func regionJSON(chatService: String, agg: String) -> String {
        "{\"chatService\":\"\(chatService)\",\"chatServiceAggregator\":\"\(agg)\"}"
    }

    // NOTE: builder byte-exactness is pinned implicitly — every chats test
    // below (and all pre-existing FfiLaterB4ChatsTests stub routes) matches
    // the segmented/query-built URLs against verbatim stub strings.

    // MARK: - regional + fallback bases: zero hostile requests

    func testHostileRegionBasesSendNothing() {
        let hostile = [
            "https://evil.example/chat",
            "http://amer.ng.msg.teams.microsoft.com",
            "https://user:pass@amer.ng.msg.teams.microsoft.com",
            "https://amer.ng.msg.teams.microsoft.com:8443",
            "https://amer.ng.msg.teams.microsoft.com.evil.example",
            "https://evilteams.microsoft.com",
            "https://graph.microsoft.com/v1.0",
        ]
        for base in hostile {
            reset()
            signIn(regionGtms: regionJSON(chatService: base, agg: base))
            http.routes[Self.csaURL] = (500, "csa down")
            XCTAssertThrowsError(
                try CoreReads.chats(limit: 20, profile: "default", ctx: ctx()),
                "region base \(base)")
            // Only the safe constant-base attempt may send; the hostile
            // region bases yield zero requests.
            XCTAssertEqual(http.urls, [Self.csaURL], "region base \(base)")
            XCTAssertFalse(
                http.urls.contains { $0.contains("evil") },
                "region base \(base)")
        }
    }

    func testFallbackSkipsDisallowedBases() {
        signIn(regionGtms: regionJSON(
            chatService: "https://evil.example/svc",
            agg: "https://evil.example/agg"))
        http.routes[Self.csaURL] = (500, "csa down")
        XCTAssertThrowsError(try CoreReads.chats(limit: 20, profile: "default", ctx: ctx()))
        XCTAssertEqual(http.urls, [Self.csaURL])
    }

    func testValidRegionFallbackStillLoads() throws {
        // Resilience control: a hostile chatService alone does not break
        // the list — the valid aggregator fallback serves it, with zero
        // requests to the hostile base.
        signIn(regionGtms: regionJSON(
            chatService: "https://evil.example/svc",
            agg: "https://chatsvcagg.teams.microsoft.com"))
        http.routes[Self.csaURL] = (500, "csa down")
        http.routes[Self.aggDefaultURL] = (200, #"{"conversations":[]}"#)
        let r = try CoreReads.chats(limit: 20, profile: "default", ctx: ctx())
        XCTAssertTrue(r.chats.isEmpty)
        XCTAssertEqual(http.urls, [Self.csaURL, Self.aggDefaultURL])
    }

    // MARK: - pagination links: zero hostile requests

    func testHostilePageLinksSendNothing() {
        let bad = [
            "https://evil.example/v1/users/ME/conversations?view=x",
            "http://amer.ng.msg.teams.microsoft.com/v1/users/ME/conversations",
            "https://user@amer.ng.msg.teams.microsoft.com/v1/users/ME/conversations",
            "https://amer.ng.msg.teams.microsoft.com:8443/v1/users/ME/conversations",
            "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/properties",
            "https://graph.microsoft.com/v1.0/me",
            "not a url",
        ]
        for link in bad {
            reset()
            signIn()
            XCTAssertThrowsError(
                try CoreReads.chats(limit: 20, profile: "default", pageLink: link, ctx: ctx()),
                "page link \(link)")
            XCTAssertTrue(http.urls.isEmpty, "page link \(link)")
        }
    }

    func testValidPageLinkStillWorks() throws {
        signIn()
        let link = "https://emea.ng.msg.teams.microsoft.com/v1/users/ME/conversations?view=mychats&syncState=s"
        http.routes[link] = (200, #"{"conversations":[]}"#)
        _ = try CoreReads.chats(limit: 20, profile: "default", pageLink: link, ctx: ctx())
        XCTAssertEqual(http.urls, [link])
    }

    // MARK: - per-conversation ids: zero hostile requests

    func testPerConversationBreakoutSendsNothing() {
        signIn()
        let svc = "https://amer.ng.msg.teams.microsoft.com"
        for evil in [
            "19:abc/def@thread.v2",
            "19:abc?x=1@thread.v2",
            "19:abc#frag@thread.v2",
            "19:abc\\evil@thread.v2",
            "",
            "  ",
        ] {
            XCTAssertNil(
                CoreReads.resolveMateName(
                    chatID: evil, selfOID: "OID-SELF",
                    skype: "FIXTURE-SKYPE", svc: svc, ctx: ctx()),
                "chat id \(evil)")
        }
        XCTAssertTrue(http.urls.isEmpty)
    }

    func testPerConversationHostileBaseSendsNothing() {
        signIn()
        XCTAssertNil(CoreReads.resolveMateName(
            chatID: "19:ok@thread.v2", selfOID: "OID-SELF",
            skype: "FIXTURE-SKYPE", svc: "https://evil.example",
            ctx: ctx()))
        XCTAssertTrue(http.urls.isEmpty)
    }

    func testMentionAndActivityHostileRegionSendNothing() {
        signIn(regionGtms: regionJSON(
            chatService: "https://evil.example/svc",
            agg: "https://evil.example/agg"))
        XCTAssertThrowsError(
            try CoreReads.mentionActivity(profile: "default", ctx: ctx()))
        XCTAssertThrowsError(
            try CoreReads.activityFeed(profile: "default", ctx: ctx()))
        XCTAssertTrue(http.urls.isEmpty)
    }
}
