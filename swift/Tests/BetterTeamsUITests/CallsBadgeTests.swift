// CallsBadgeTests.swift — P2#8: the Calls rail badge shows missed calls
// since last visit (same count as the subtitle; nil when none).
import XCTest

import OstMacCore
@testable import BetterTeamsUI

@MainActor
final class CallsBadgeTests: XCTestCase {
    func testBadgeMirrorsMissedCount() {
        let app = AppState(args: ["--demo"])
        let m = WindowModel(graph: app, accountKey: "demo", options: LaunchOptions(args: ["--demo"]))
        let nav = Navigator(model: m)
        m.navigator = nav
        addTeardownBlock { _ = nav }
        let s = CallsSection()
        let n = CallsSection.rows(m).filter(\.isMissed).count
        XCTAssertGreaterThan(n, 0, "control: demo seeds a missed call")
        XCTAssertEqual(s.badge(m), n)
        XCTAssertEqual(s.subtitle(m), n == 1 ? "1 missed call" : "\(n) missed calls")
        XCTAssertEqual(s.badgeChanges(m).count, 2, "history + activity publishers")
    }

    func testBadgeNilWithoutApp() {
        let chats = ChatListViewModel(fetcher: { _ in ChatsResponse(ok: true, chats: []) })
        let graph = AccountWindowGraph(account: AccountRecord(id: "calls-badge-test", displayName: "Test"),
                                       chats: chats)
        let m = WindowModel(graph: graph, accountKey: "calls-badge-test",
                            options: LaunchOptions(args: ["--evidence"]))
        let s = CallsSection()
        XCTAssertNil(s.badge(m))
        XCTAssertTrue(s.badgeChanges(m).isEmpty)
    }

    /// msg-s4d R17: visiting the list marks rows seen — the badge
    /// counts missed calls since last visit only.
    func testBadgeClearsAfterVisit() {
        let app = AppState(args: ["--demo"])
        let m = WindowModel(graph: app, accountKey: "demo", options: LaunchOptions(args: ["--demo"]))
        let nav = Navigator(model: m)
        m.navigator = nav
        addTeardownBlock { _ = nav }
        let s = CallsSection()
        XCTAssertNotNil(s.badge(m), "control: demo seeds a missed call")
        app.history.markSeen(rowIDs: Set(CallsSection.rows(m).map(\.id)))
        XCTAssertNil(s.badge(m))
        XCTAssertEqual(s.subtitle(m), "")
    }

    /// msg-s4d R17: two genuinely distinct missed calls both list and
    /// both badge — dedupe is by call identity, not caller + window.
    func testTwoDistinctMissedCallsBothBadge() {
        let recA = CallRecord(id: "a", direction: .missed, peer: "8:orgid:x", peerName: "X",
                              thread: "19:t", startedAt: 1_000, endedAt: 1_020)
        let recB = CallRecord(id: "b", direction: .missed, peer: "8:orgid:x", peerName: "X",
                              thread: "19:t", startedAt: 1_060, endedAt: 1_080)
        let twinA = ActivityItem(kind: .missedCall, chatID: "19:t", messageID: "a",
                                 actor: "X", at: 1_000, callerID: "8:orgid:x")
        let evB = ActivityItem(kind: .missedCall, chatID: "19:t", messageID: "evB",
                               actor: "X", at: 1_060, callerID: "8:orgid:x")
        let rows = CallsRowModel.rows(history: [recB, recA], activity: [twinA, evB], hidden: [])
        XCTAssertEqual(rows.count, 3, "records + the identity-free event row")
        XCTAssertTrue(rows.contains { $0.id == "rec:a" })
        XCTAssertTrue(rows.contains { $0.id == "rec:b" })
        XCTAssertTrue(rows.contains { $0.id == "act:" + evB.id })
        XCTAssertFalse(rows.contains { $0.id == "act:" + twinA.id }, "identity twin dedupes")
    }
}
